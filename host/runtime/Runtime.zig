//! Wraith in a game, started by `wraith_init`. It joins the daemon and runs plugins, all on its own threads, as the game's can have tiny stacks.

const std = @import("std");
const builtin = @import("builtin");
const build_info = @import("build_info");
const os = @import("lib_os");
const usage = @import("lib_usage");
const lib_imgui = @import("lib_imgui");
const Fibers = @import("host_fibers").Fibers;
const mem = @import("host_mem");
const hook = @import("host_hook");
const debug = @import("host_debug");
const wraith = @import("wraith");
const core = @import("shared_core");
const link = @import("shared_link");
const stores = @import("shared_games").stores;
const W = wraith.Wraith;
const L = link.Link;
const skry = wraith.skry;
const Shaders = @import("graphics/Shaders.zig");
const About = @import("About.zig");
const crash = @import("crash/handler.zig");
const Log = @import("shared_log");
const LogConsole = @import("LogConsole.zig");
const Api = @import("shared_units");
const Game = @import("game/Game.zig");
const Assets = @import("assets/Assets.zig");
const GameFiles = @import("files/GameFiles.zig");
const Types = @import("types/Types.zig");
const Display = @import("Display.zig");
const Originals = @import("game/Originals.zig");
const SigCache = @import("game/SigCache.zig");
const Bridges = @import("Bridges.zig");
const Plugins = @import("Plugins.zig");
const HostPlugin = @import("HostPlugin.zig");
const History = @import("history/History.zig");
const Scene = @import("scene/Scene.zig");
const Store = @import("settings/Store.zig");
const Tasks = @import("Tasks.zig");
const Usage = @import("Usage.zig");
const handover = @import("lib_handover");
const skry_rt = @import("skry_rt");
const rt = @import("skry_rt_zig");

const Runtime = @This();

fibers: Fibers,

/// Makes its promises. Its plugins' have their own.
runtime: rt.Runtime,

api: Api,

/// Between plugins' units, and theirs and the API's.
bridges: Bridges,
log: Log,
console: ?*LogConsole = null,
plugins: Plugins = undefined,
host_plugin: HostPlugin = .{},

/// Saved results of joining.
found: std.heap.ArenaAllocator,

/// Names in the game.
names: Game.Names = undefined,

/// Their project and address list.
player: Game.Player = undefined,

types: Types = undefined,

display: Display = undefined,
game_files: GameFiles = .{},
assets: Assets,
settings: Store = undefined,
scene: Scene = undefined,
history: History = undefined,

/// The game's code from before hooks.
originals: Originals = undefined,

/// Where sigs were found in this game, from when it's known which it is.
sigs: ?SigCache = null,

/// Runs its plugins' detours.
runner: hook.Runner = undefined,

figures: Usage,
about: About,

/// The daemon's pipe, from `Init`. Empty for this user's own.
pipe: []const u8,

/// Which plugins the game was started with.
plugins_from: L.PluginsFrom,

unit: core.Unit,
line: ?*core.Line = null,
daemon: L.Daemon = .none,

/// `run`, its own task.
main: Fibers.Group = .{},

stopping: os.atomic.Value(bool) = .init(false),

const scope = "wraith.runtime";

/// Its own memory, counted by purpose.
const gpa = usage.heap.named("runtime");

/// The most a task's stack can grow to. Smaller on x86, which has less address space.
pub const task_stack: usize = if (builtin.cpu.arch == .x86) 2 << 20 else 8 << 20;

/// Starts it from what its loader wrote.
pub fn start(init: *const L.Init) !*Runtime {
    // Before anything of skry_rt's is used
    skry_rt.task_local.gpa = usage.heap.named("tasks' values");
    // Before a tool's drawn
    lib_imgui.setAllocator(usage.heap.named("tools"));
    usage.timing.is_ours = startedHere;
    const r = try gpa.create(Runtime);
    errdefer gpa.destroy(r);
    const wide = std.mem.sliceTo(&init.pipe, 0);
    const pipe = std.unicode.utf16LeToUtf8Alloc(gpa, wide) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else error.InvalidPipe;
    errdefer gpa.free(pipe);
    const runtime: rt.Runtime = .from(try skry_rt.Runtime.create(usage.heap.named("promises")));
    errdefer runtime.drop();
    r.* = .{ .fibers = undefined, .runtime = runtime, .api = try .init(usage.heap.named("api")), .bridges = .{ .a = usage.heap.named("bridges") }, .log = .init(usage.heap.named("log")), .found = .init(gpa), .figures = .{ .runtime = runtime, .fibers = &r.fibers }, .about = undefined, .assets = undefined, .pipe = pipe, .plugins_from = init.pluginsFrom, .unit = undefined };
    errdefer r.found.deinit();
    r.about = try .init(r.found.allocator());
    r.assets = try .init(usage.heap.named("assets"));
    errdefer r.assets.deinit();
    errdefer r.api.deinit();
    errdefer r.bridges.deinit();
    errdefer r.log.deinit();
    r.unit = try link.unit(usage.heap.named("link"));
    errdefer r.unit.deinit();
    try r.fibers.init(usage.heap.named("fibers"), .{ .stack = task_stack, .max_idle = 16 });
    errdefer r.fibers.deinit();
    try r.names.init(usage.heap.named("names"));
    errdefer r.names.deinit();
    r.names.wakeOn(&r.fibers);
    errdefer r.names.wakeOn(null);
    r.player.init(usage.heap.named("project"), &r.fibers, &r.log, &r.names);
    errdefer r.player.deinit();
    try r.types.init(usage.heap.named("types"), &r.fibers, &r.names, &r.api);
    errdefer r.types.deinit();
    r.settings = .{ .a = usage.heap.named("settings"), .chosen = &r.player.chosen, .runtime = runtime, .log = &r.log, .input = &r.display.input };
    r.history = .{ .a = usage.heap.named("history"), .log = &r.log };
    errdefer r.history.deinit();
    try r.scene.init(usage.heap.named("scene"), &r.log, &r.bridges, &r.api.unit, r.api.variant);
    errdefer r.scene.deinit();
    try r.plugins.init(runtime, .{ .a = usage.heap.named("plugins"), .fibers = &r.fibers, .api = &r.api, .bridges = &r.bridges, .log = &r.log, .names = &r.names, .player = &r.player, .types = &r.types, .display = &r.display, .settings = &r.settings, .scene = &r.scene, .history = &r.history, .usage = .from(&r.figures), .about = &r.about, .game_files = &r.game_files, .assets = &r.assets, .daemon = &r.daemon, .host_plugin = &r.host_plugin });
    errdefer r.plugins.deinit();
    try mem.probe.init();
    errdefer mem.probe.deinit();
    r.originals.take(&r.fibers, &init.held);
    errdefer r.originals.release();
    r.runner = Game.runner(&r.fibers);
    hook.setRunner(&r.runner);
    Log.for_std.store(&r.log, .release);
    crash.install(&r.log.recent, &r.unit);
    errdefer crash.uninstall();
    // A daemon with its own pipe says where when joining
    if (pipe.len == 0) r.reportIn(core.Roots.ofUser(r.found.allocator()) catch null, r.about.said.bin.slice());
    r.display.init(.{ .graphics = usage.heap.named("graphics"), .audio = usage.heap.named("audio"), .input = usage.heap.named("input"), .windows = usage.heap.named("windows"), .overlay = usage.heap.named("overlay") }, &r.fibers);
    try r.display.graphics.declare(&r.api.unit, r.api.variant, &r.bridges);
    r.scene.follow(&r.display.graphics.phases);
    r.display.overlay.layers.camera = .{ .context = r, .now = cameraNow };
    r.display.start(init.early, .at(@intCast(init.handover))) catch |err| r.print(.err, "can't hook the game's graphics: {t}", .{err});
    errdefer _ = r.display.deinit(null);
    r.game_files.start(usage.heap.named("game files"));
    errdefer _ = r.game_files.deinit();
    r.scene.time.clocks = try .create(usage.heap.named("clocks"));
    errdefer if (r.scene.time.clocks) |c| {
        _ = c.destroy();
    };
    r.plugins.on_set = .{ .context = r, .call = saveOff };
    r.plugins.on_listed = .{ .context = r, .call = tellListed };
    if (init.console) r.openConsole();
    errdefer if (r.console) |c| c.close();
    try r.main.start(&r.fibers, r, run);
    return r;
}

/// A windows' thread, which `lib_os` didn't make.
fn startedHere() bool {
    return debug.stops.isOurs(os.thread.startOf(null));
}

fn cameraNow(context: *anyopaque) ?W.Camera {
    const r: *Runtime = @ptrCast(@alignCast(context));
    return r.scene.camera();
}

/// Stops plugins, leaves the daemon and frees everything. Don't call it from its own tasks. False if a call is stuck in a hook.
pub fn finish(r: *Runtime, out: ?*handover.Writer) bool {
    r.stopping.store(true, .release);
    r.plugins.wake.set();
    r.main.wait(&r.fibers);
    if (r.line) |l| l.destroy();
    r.plugins.deinit();
    debug.debugger.deinit();
    crash.uninstall();
    r.figures.deinit();
    r.settings.deinit();
    if (r.sigs) |*c| c.close();
    r.assets.names.close();
    const clocks_gone = if (r.scene.time.clocks) |c| c.destroy() else true;
    const files_gone = r.game_files.deinit();
    if (!r.display.deinit(out) or !clocks_gone or !files_gone or !hook.deinit()) {
        r.print(.err, "a call is still in a hook, so it stays loaded", .{});
        return false;
    }
    // Once no hook can tick it or draw from it
    r.history.deinit();
    r.scene.deinit();
    r.assets.deinit();
    hook.setRunner(null);
    Log.for_std.store(null, .release);
    r.originals.release();
    mem.probe.deinit();
    r.types.deinit();
    r.player.deinit();
    r.names.wakeOn(null);
    r.fibers.deinit();
    r.names.deinit();
    r.unit.deinit();
    if (r.console) |c| c.close();
    r.log.deinit();
    r.bridges.deinit();
    r.api.deinit();
    r.about.deinit();
    r.found.deinit();
    r.runtime.drop();
    gpa.free(r.pipe);
    gpa.destroy(r);
    return true;
}

/// Its main task.
fn run(r: *Runtime) void {
    r.join() catch |err| r.print(.err, "can't reach the daemon: {t}", .{err});
    // What joining told it is done with
    Tasks.letGo();
    r.host_plugin.start(r.plugins.host) catch |err| r.print(.err, "can't load Wraith's plugin: {t}", .{err});
    if (r.host_plugin.plugin) |p| r.display.overlay.start(p) catch |err| r.print(.err, "can't draw over the game: {t}", .{err});
    r.plugins.start() catch {};
    while (!r.stopping.load(.acquire)) {
        r.plugins.wake.wait();
        r.plugins.step();
    }
    r.plugins.stop();
    r.plugins.idle();
    r.display.overlay.stop();
    r.host_plugin.stop();
    r.player.chosen.flush();
}

/// Says which game this is, and reads the plugins the daemon picks for it.
fn join(r: *Runtime) !void {
    const io = r.fibers.io();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const exe = r.about.said.exe.slice();
    var install = try stores.identifyGame(a, io, exe, try .ofMachine(a, null));

    var connecting: Connecting = .{ .pipe = r.pipe };
    r.fibers.runBlocking(&connecting, Connecting.run);
    const conn = try connecting.result;
    const l = core.Line.create(usage.heap.named("link"), io, r.runtime, conn, &r.unit) catch |err| {
        var c = conn;
        c.deinit();
        return err;
    };
    r.line = l;
    const control = W.PluginControl.from(&r.plugins.control);
    try l.peer.serve(r.unit.decl("Wraith.PluginControl"), .{ .self = @intFromPtr(control.self), .table = @intFromPtr(control.table) });
    const figures = W.Usage.from(&r.figures);
    try l.peer.serve(r.unit.decl("Wraith.Usage"), .{ .self = @intFromPtr(figures.self), .table = @intFromPtr(figures.table) });
    const told = L.Runtime.from(r);
    try l.peer.serve(r.unit.decl("Wraith.Link.Runtime"), .{ .self = @intFromPtr(told.self), .table = @intFromPtr(told.table) });
    const pair = try l.peer.client(r.unit.decl("Wraith.Link.Daemon"));
    r.daemon = .{ .self = @ptrFromInt(@as(usize, @intCast(pair.self))), .table = @ptrFromInt(@as(usize, @intCast(pair.table))) };
    try l.start();

    const joined = r.daemon.join(.{
        .pid = std.os.windows.GetCurrentProcessId(),
        .exe = .from(exe),
        .arch = if (builtin.cpu.arch == .x86) .x86 else .x64,
        .version = r.about.said.version,
        .install = install,
        .pluginsFrom = r.plugins_from,
    });
    // Valid until this thread takes it again, so read it now
    const found = try rt.await(io, joined);
    if (found.engine.get() != null) install.engine = found.engine;
    r.player.targets.here = try hereOf(r.found.allocator(), exe, &install);
    if (found.console) r.openConsole();
    r.takeTheme(found.theme);
    const roots: core.Roots = .{ .roaming = found.roaming.slice(), .local = found.local.slice() };
    try r.setRoots(roots, &install, found.bin.slice());
    r.reportIn(roots, r.about.said.bin.slice());
    if (r.plugins_from == .builtin) r.print(.info, "started without plugins, so its project isn't opened", .{}) else try r.player.project.begin(try roots.project(a, install.id.slice()), install.name.optional() orelse std.fs.path.stem(exe));
    r.openSigs(try roots.gameSigs(a, install.id.slice())) catch |err| r.print(.warn, "can't save the signature cache: {t}", .{err});
    r.assets.names.open(&r.fibers, try roots.gameNames(a, install.id.slice())) catch |err| r.print(.warn, "can't save asset names: {t}", .{err});
    for (found.plugins.slice()) |f| try r.plugins.read(io, f.folder.slice(), .{ .source = f.source, .off = f.off, .from = f.from.slice() });
    r.print(.info, "attached to {s}, with {d} plugin{s}", .{ install.name.optional() orelse install.id.slice(), found.plugins.len, if (found.plugins.len == 1) "" else "s" });
}

/// What the games of plugins are told by, in `a`.
fn hereOf(a: std.mem.Allocator, exe: []const u8, install: *const W.Install) !@import("shared_plugins").games.Here {
    var ids: std.ArrayList([]const u8) = .empty;
    for ([_]?[]const u8{ install.id.slice(), install.game.optional() }) |id| try ids.append(a, try a.dupe(u8, id orelse continue));
    return .{
        .exe = try a.dupe(u8, std.fs.path.basename(exe)),
        .ids = ids.items,
        .engine = if (install.engine.get()) |e| try a.dupe(u8, e.id.slice()) else null,
    };
}

/// Called by the daemon on its line's thread when the player changes the theme.
pub fn setTheme(r: *Runtime, theme: W.Theme) wraith.Skry.Done {
    r.takeTheme(theme);
    return .ready(r.runtime);
}

/// For the daemon, on its line's thread: the game's plugins changed. Answers once that's in effect.
pub fn setPlugins(r: *Runtime, found: []L.Found) wraith.Skry.Done {
    const pair = rt.make(r.runtime, wraith.Skry.Done) catch return .none;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const list = arena.allocator().alloc(Plugins.Found, found.len) catch {
        pair.resolver.fail(.internal);
        return pair.promise;
    };
    for (found, list) |f, *o| o.* = .{ .folder = f.folder.slice(), .read = .{ .source = f.source, .off = f.off, .from = f.from.slice(), .restart = f.restart, .replaces = f.replaces.get(), .disabled = f.disabled.optional() } };
    r.plugins.change(r.fibers.io(), list, pair.resolver) catch pair.resolver.fail(.internal);
    return pair.promise;
}

/// For the daemon, on its line's thread.
pub fn readLog(r: *Runtime, from: u64) wraith.Skry.Promise(W.LogPage) {
    const pair = rt.make(r.runtime, wraith.Skry.Promise(W.LogPage)) catch return .none;
    if (r.log.since(rt.holding(&pair.resolver), from)) |page| rt.resolve(pair.resolver, page) else |_| pair.resolver.fail(.internal);
    return pair.promise;
}

const Data = wraith.skry.Result(W.FilesError, wraith.skry.ConstSlice(u8));

/// Called by the daemon on its line's thread, to read a shader's files in this game.
pub fn readShader(r: *Runtime, path: []const u8, plugin: []const u8) wraith.Skry.Promise(Data) {
    const pair = rt.make(r.runtime, wraith.Skry.Promise(Data)) catch return .none;
    const a = rt.holding(&pair.resolver);
    const is_file = std.fs.path.isAbsolute(path);
    const given = if (is_file) Shaders.readFile(&r.player.project, r.runtime, r.fibers.io(), a, path) else Shaders.readLibrary(&r.plugins, r.runtime, r.fibers.io(), a, plugin, path);
    const data = given catch |err| {
        rt.resolve(pair.resolver, Data.from(err));
        return pair.promise;
    };
    rt.resolve(pair.resolver, Data.from(@as(wraith.skry.ConstSlice(u8), .from(data))));
    return pair.promise;
}

fn takeTheme(r: *Runtime, theme: W.Theme) void {
    r.about.theme.store(theme, .monotonic);
    crash.setTheme(theme);
}

/// Sets the settings folders and game details, before any plugins exist.
fn setRoots(r: *Runtime, roots: core.Roots, install: *const W.Install, bin: []const u8) !void {
    const a = r.found.allocator();
    const copy = try r.unit.copyOf("Wraith.Install", install, a);
    const in: *const W.Install = @ptrCast(@alignCast(copy.value.ptr));
    const lasting: core.Roots = .{ .roaming = try a.dupe(u8, roots.roaming), .local = try a.dupe(u8, roots.local) };
    try r.about.joined(a, in.*, lasting, try a.dupe(u8, bin));
    try r.player.chosen.begin(lasting, in.id.slice());
}

/// Where crashes are reported and the log's written, once it's known.
fn reportIn(r: *Runtime, roots: ?core.Roots, bin: []const u8) void {
    const in = roots orelse return r.print(.warn, "crashes won't be reported or logged, no folder for them", .{});
    if (r.log.file == null) r.logIn(in) catch |err| r.print(.warn, "can't write the log to a file: {t}", .{err});
    crash.reportIn(gpa, in, r.about.said.exe.slice(), bin) catch |err| r.print(.warn, "crashes won't be reported: {t}", .{err});
}

/// `<exe>-<pid>.log` in `Roots.logs`, by the exe's name, as the game isn't known yet.
fn logIn(r: *Runtime, roots: core.Roots) !void {
    const exe = r.about.said.exe.slice();
    const pid = std.os.windows.GetCurrentProcessId();
    const dir = try roots.logs(gpa, std.fs.path.stem(exe));
    defer gpa.free(dir);
    const name = try std.fmt.allocPrint(gpa, "{s}-{d}.log", .{ std.fs.path.stem(exe), pid });
    defer gpa.free(name);
    const heading = try std.fmt.allocPrint(gpa, "{s} (pid {d}), Wraith {s}", .{ std.fs.path.basename(exe), pid, build_info.version });
    defer gpa.free(heading);
    try r.log.openFile(dir, name, heading);
}

fn openSigs(r: *Runtime, path: []const u8) !void {
    r.sigs = @as(SigCache, undefined);
    errdefer r.sigs = null;
    try r.sigs.?.open(usage.heap.named("sigs"), &r.fibers, path);
}

/// Waits for the pipe, and for the daemon to start if it isn't running.
const Connecting = struct {
    pipe: []const u8,
    result: anyerror!os.pipe.Connection = undefined,

    fn run(c: *Connecting) void {
        const a = usage.heap.named("link");
        c.result = if (c.pipe.len == 0) core.daemon.connect(a) else os.pipe.connect(a, c.pipe, 2000);
    }
};

fn openConsole(r: *Runtime) void {
    if (r.console != null) return;
    r.console = LogConsole.open(usage.heap.named("console"), &r.log) catch |err| return r.print(.warn, "can't open a console: {t}", .{err});
}

/// Tells the daemon to save a plugin being turned on or off.
fn saveOff(context: *anyopaque, id: []const u8, on: bool) void {
    const r: *Runtime = @ptrCast(@alignCast(context));
    if (r.line == null) return;
    r.daemon.setPlugin(id, on).drop();
}

/// Tells the daemon the game's plugins have changed, for whoever shows them.
fn tellListed(context: *anyopaque) void {
    const r: *Runtime = @ptrCast(@alignCast(context));
    if (r.line == null) return;
    r.daemon.pluginsChanged().drop();
}

fn print(r: *Runtime, level: W.Level, comptime fmt: []const u8, args: anytype) void {
    const message = std.fmt.allocPrint(gpa, fmt, args) catch return;
    defer gpa.free(message);
    r.log.write(level, scope, message);
}

/// The only runtime in this game. Guarded by `current_lock`, as a proxy and the daemon can load it at once.
var current: ?*Runtime = null;

/// Stopped with a call still running, so it can't unload or start again.
var stuck = false;

var current_lock: os.sync.Mutex = .{};

/// Named for the game, so another copy of the runtime loaded from elsewhere, whose globals are its own, sees it's in.
var marker: ?os.sys.Win32.Foundation.HANDLE = null;

/// False if a runtime's in this game already.
fn mark() bool {
    const sys = os.sys;
    var name: [64]u8 = undefined;
    const text = std.fmt.bufPrint(&name, "Local\\Wraith.Runtime.{d}", .{sys.Win32.System.Threading.GetCurrentProcessId()}) catch unreachable;
    var wide: [64:0]u16 = undefined;
    wide[std.unicode.utf8ToUtf16Le(&wide, text) catch unreachable] = 0;
    // Without one, the globals still keep this copy to one
    const event = sys.opt(sys.Win32.System.Threading.CreateEventW(null, sys.of(true), sys.of(false), &wide)) orelse return true;
    if (sys.Win32.Foundation.GetLastError() == .ERROR_ALREADY_EXISTS) {
        _ = sys.Win32.Foundation.CloseHandle(event);
        return false;
    }
    marker = event;
    return true;
}

fn unmark() void {
    if (marker) |m| _ = os.sys.Win32.Foundation.CloseHandle(m);
    marker = null;
}

/// `wraith_init`, on a thread made by the loader. Copies its argument, starts and returns.
pub fn wraithInit(arg: ?*anyopaque) callconv(.winapi) u32 {
    const init: *const L.Init = @ptrCast(@alignCast(arg orelse return 2));
    var b: Beginning = .{ .init = init };
    onOurThread(&b, Beginning.run);
    return b.code;
}

const Beginning = struct {
    init: *const L.Init,
    code: u32 = 3,

    fn run(b: *Beginning) void {
        current_lock.lock();
        defer current_lock.unlock();
        if (current != null or stuck or !mark()) {
            b.code = L.alreadyIn;
            return;
        }
        current = start(b.init) catch return unmark();
        b.code = 0;
    }
};

/// `wraith_unload`: stops everything and unloads the runtime. The exit code is the bytes leaked, or the max if `stuck`.
pub fn wraithUnload(arg: ?*anyopaque) callconv(.winapi) u32 {
    var e: Ending = .{ .unload = @ptrCast(@alignCast(arg)) };
    onOurThread(&e, Ending.run);
    if (stuck) return e.left;
    const self = os.Library.containing(@ptrCast(&wraithUnload)) orelse return 1;
    self.closeAndExitThread(e.left);
}

const Ending = struct {
    unload: ?*L.Unload,
    left: u32 = 0,

    fn run(e: *Ending) void {
        current_lock.lock();
        defer current_lock.unlock();
        e.stop();
        current = null;
        if (stuck) {
            e.left = std.math.maxInt(u32);
            return;
        }
        unmark();
        // No slot's end left pointing into code about to go
        skry_rt.releaseAll();
        e.left = std.math.lossyCast(u32, usage.heap.liveBytes());
        @import("Scopes.zig").releaseAll();
        usage.releaseAll();
    }

    fn stop(e: *Ending) void {
        const r = current orelse return;
        const unload = e.unload orelse {
            stuck = !r.finish(null);
            return;
        };
        var out: handover.Writer = .init(usage.heap.named("handover"));
        defer out.deinit();
        stuck = !r.finish(&out);
        if (stuck) return;
        // Its own pages, as our heaps are freed with us
        const block = std.heap.page_allocator.alignedAlloc(u8, .fromByteUnits(handover.alignment), out.size()) catch return;
        out.write(block);
        unload.handover = @intFromPtr(block.ptr);
    }
};

/// Runs it on a thread with our usual stack size and waits. Runs here if it can't make one.
fn onOurThread(ctx: anytype, comptime function: fn (@TypeOf(ctx)) void) void {
    const thread = os.thread.spawn("Wraith runtime", ctx, function) catch return function(ctx);
    thread.join();
}
