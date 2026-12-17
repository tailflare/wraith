//! .NET with our helper loaded: the game's, or else our own, started when a plugin first needs it. Loads each .NET plugin into its own context.

const std = @import("std");
const builtin = @import("builtin");
const os = @import("lib_os");
const clr = @import("lib_clr");
const helper = @import("clr_helper");
const wraith = @import("wraith");
const rt = @import("skry_rt_zig");
const H = @import("wraith_managed_clr").Wraith.Managed.Clr;

const W = wraith.Wraith;
const skry = wraith.skry;
const io = std.Io.Threaded.global_single_threaded.io();

/// How often to look, how long to wait after its DLL loads so we don't race the game's setup, and how long the game has to start it.
const look_ms = 250;
const settle_ms = 1000;
const start_ms = 30_000;

const config_name = "wraith-clr.runtimeconfig.json";

gpa: std.mem.Allocator,
api: W.Api,

/// Guards the rest. Held while joining or starting one, so there's only ever one.
lock: os.sync.Mutex = .{},
reflector: H.Reflector = .none,

const Dotnet = @This();

pub const Error = error{
    /// This Wraith was built without the .NET SDK.
    NoHelper,

    /// It belongs to another Wraith.
    OtherHelper,

    /// The game has no .NET, and this is only for games that do.
    NoneInGame,

    /// It's told to give up.
    Stopped,
} || clr.Error;

/// Why one couldn't be had.
pub const Problem = struct {
    err: Error,
    why: clr.Why,

    pub fn format(p: Problem, w: *std.Io.Writer) std.Io.Writer.Error!void {
        switch (p.err) {
            error.NoHelper => try w.writeAll("this build of Wraith has no .NET support"),
            error.OtherHelper => try w.writeAll("another version of Wraith has used .NET in this game. Restart the game"),
            error.NoneInGame => try w.writeAll("it needs a game with .NET"),
            error.Stopped => try w.writeAll("it was told to stop"),
            error.NoWayIn => try w.writeAll("the game starts .NET in an unsupported way"),
            error.NotRunning => try w.writeAll("the game loaded .NET but never started it"),
            error.NoDotnet => try w.writeAll("Wraith's .NET files are missing"),
            error.Refused => try w.print("{s}: {s}", .{ if (p.why.isTooOld()) "the game's .NET is older than 10" else ".NET didn't start", p.why.message() }),
            else => try w.print("{t}", .{p.err}),
        }
    }
};

/// The game's, once it has started it.
pub fn game(d: *Dotnet, why: *clr.Why) Error!H.Reflector {
    if (!d.sleep(settle_ms)) return error.Stopped;
    var waited: i64 = 0;
    while (true) : (waited += look_ms) {
        why.clear();
        return d.open(.join, why) catch |err| {
            const starting = err == error.NotRunning or (err == error.Refused and !why.isTooOld());
            if (!starting or waited >= start_ms) return err;
            if (!d.sleep(look_ms)) return error.Stopped;
            continue;
        };
    }
}

/// The one a plugin of `file` runs in.
fn forPlugin(d: *Dotnet, file: []const u8, if_none: W.IfNoDotnet, why: *clr.Why) Error!H.Reflector {
    var waited: i64 = 0;
    // One in the game first would stop it starting its own
    while (!clr.isRunning() and waited < start_ms and d.isDue()) : (waited += look_ms) if (!d.sleep(look_ms)) return error.Stopped;
    if (if_none == .wait and !clr.isRunning()) std.log.info("{s} is waiting for the game's .NET", .{file});
    while (true) {
        if (clr.isRunning()) {
            if (d.isOurs()) return d.open(.start, why);
            return d.game(why) catch |err| {
                // Its DLL's there, with more time for the rest
                if (err == error.NotRunning and if_none == .wait) continue;
                return err;
            };
        }
        switch (if_none) {
            .start => return d.open(.start, why),
            .wait => if (!d.sleep(look_ms)) return error.Stopped,
            else => return error.NoneInGame,
        }
    }
}

fn open(d: *Dotnet, how: enum { join, start }, why: *clr.Why) Error!H.Reflector {
    d.lock.lock();
    defer d.lock.unlock();
    if (d.reflector.table != null) return d.reflector;
    if (helper.dll.len == 0) return error.NoHelper;
    const config = try d.beside();
    defer d.gpa.free(config);
    const net: clr = if (how == .join or clr.isRunning()) try .join(d.gpa, config, why) else blk: {
        const root = try d.folder() orelse return error.NoDotnet;
        defer d.gpa.free(root);
        break :blk try .start(d.gpa, io, config, root, why);
    };
    const Open = *const fn (skry.String) callconv(.c) H.Reflector;
    // Keep one that exists. Asking .NET for it first would make it remember that it's missing
    net.load(helper.dll) catch {};
    const reflector = (try net.function(Open, "Wraith.Clr.Exports, wraith-clr", "Open"))(.from(H.Reflector.skry_hash));
    if (reflector.table == null) return error.OtherHelper;
    d.reflector = reflector;
    if (how == .start) std.log.info("plugins are using Wraith's .NET {s}", .{reflector.version().slice()});
    return reflector;
}

/// Our config, which says the .NET the helper needs.
fn beside(d: *Dotnet) Error![]u8 {
    const dll = try os.module.pathOf(d.gpa, os.module.selfBase()) orelse return error.Unexpected;
    defer d.gpa.free(dll);
    return std.fs.path.join(d.gpa, &.{ std.fs.path.dirname(dll) orelse ".", config_name });
}

/// Wraith's .NET, in `dotnet\x64` or `x86` next to its DLL. Null if it's missing, like in some tests.
fn folder(d: *Dotnet) error{OutOfMemory}!?[]u8 {
    const dir = std.fs.path.dirname(d.api.about().runtime.slice()) orelse return null;
    return try std.fmt.allocPrint(d.gpa, "{s}\\dotnet\\{s}", .{ dir, if (builtin.cpu.arch == .x86) "x86" else "x64" });
}

/// Whether the .NET in this process is Wraith's, not the game's.
pub fn isOurs(d: *Dotnet) bool {
    const base = os.module.findBase(clr.fxr.coreclr_name) orelse return false;
    const path = (os.module.pathOf(d.gpa, base) catch null) orelse return false;
    defer d.gpa.free(path);
    const root = (d.folder() catch null) orelse return false;
    defer d.gpa.free(root);
    return std.ascii.startsWithIgnoreCase(path, root);
}

/// Whether the game has its own .NET that hasn't started yet, judging by the files next to its exe.
fn isDue(d: *Dotnet) bool {
    var looking: Looking = .{ .dotnet = d };
    d.api.tasks().blocking(.init(&looking, Looking.run));
    return looking.due;
}

const Looking = struct {
    dotnet: *Dotnet,
    due: bool = false,

    fn run(l: *Looking) void {
        l.due = l.dotnet.look();
    }
};

fn look(d: *Dotnet) bool {
    if (os.module.findBase(clr.fxr.library_name) != null) return true;
    const exe = d.api.about().exe.slice();
    const config = std.fmt.allocPrint(d.gpa, "{s}.runtimeconfig.json", .{std.fs.path.stem(exe)}) catch return false;
    defer d.gpa.free(config);
    if (d.has(config) or d.has(clr.fxr.coreclr_name)) return true;
    // Unity's on neither of its others
    return d.has("UnityPlayer.dll") and !d.has("GameAssembly.dll") and !d.has("MonoBleedingEdge") and !d.has("Mono");
}

/// In its folder.
fn has(d: *Dotnet, name: []const u8) bool {
    const found = rt.await(io, d.api.files().info(.game, .from(name))) catch return false;
    _ = found.get() catch return false;
    return true;
}

/// False as its task's cancelled.
fn sleep(d: *Dotnet, ms: i64) bool {
    return d.api.tasks().sleep(ms * std.time.ns_per_ms);
}

// `Wraith.DotnetLoader`

pub fn load(d: *Dotnet, path: skry.String, if_none: W.IfNoDotnet) skry.Result(W.DotnetError, W.DotnetAssembly) {
    return .from(d.assembly(path, if_none));
}

fn assembly(d: *Dotnet, path: skry.String, if_none: W.IfNoDotnet) W.DotnetError.Error!W.DotnetAssembly {
    const runtime = d.api.runtime();
    var why: clr.Why = .init(d.gpa);
    defer why.deinit();
    const reflector = d.forPlugin(std.fs.path.basename(path.slice()), if_none, &why) catch |err| return rt.explain(runtime, error.Failed, "{f}", .{Problem{ .err = err, .why = why }});
    const a = d.gpa.create(Assembly) catch return rt.explain(runtime, error.Failed, "out of memory", .{});
    errdefer d.gpa.destroy(a);
    const file = d.gpa.dupe(u8, std.fs.path.basename(path.slice())) catch return rt.explain(runtime, error.Failed, "out of memory", .{});
    errdefer d.gpa.free(file);
    var said: skry.String = .empty;
    const id = reflector.loadPlugin(path, &said);
    if (id == 0) return rt.explain(runtime, error.Failed, "{s}", .{said.slice()});
    a.* = .{ .gpa = d.gpa, .reflector = reflector, .id = id, .file = file };
    return .from(a);
}

/// `Wraith.DotnetAssembly`.
const Assembly = struct {
    gpa: std.mem.Allocator,
    reflector: H.Reflector,
    id: usize,
    file: []const u8,

    pub fn find(a: *Assembly, name: skry.String) usize {
        return a.reflector.pluginExport(a.id, name);
    }

    pub fn drop(a: *Assembly) void {
        if (!a.reflector.unloadPlugin(a.id)) std.log.warn("{s} is still in memory. A thread, timer or event handler may still be using it", .{a.file});
        a.gpa.free(a.file);
        a.gpa.destroy(a);
    }
};
