//! Attaches Wraith to a game and detaches it, whether it's running, we start it, or something else does.

const std = @import("std");
const os = @import("lib_os");
const inject = @import("inject.zig");
const Watch = @import("Watch.zig");
const Copies = @import("Copies.zig");
const L = @import("shared_link").Link;
const C = @import("shared_commands").Commands;
const W = @import("wraith").Wraith;

const log = std.log.scoped(.daemon);

pub const Error = C.BootError.Error;

/// Finds a process by pid or exe name. `.exe` is optional and case is ignored.
pub fn pidOf(target: []const u8) Error!u32 {
    if (std.fmt.parseInt(u32, target, 10)) |pid| return pid else |_| {}
    var all = os.process.Processes.init() catch return error.Failed;
    defer all.deinit();
    while (all.next()) |p| {
        if (std.ascii.eqlIgnoreCase(p.name, target)) return p.pid;
        if (p.name.len == target.len + 4 and std.ascii.endsWithIgnoreCase(p.name, ".exe") and std.ascii.startsWithIgnoreCase(p.name, target)) return p.pid;
    }
    return error.NotFound;
}

/// The process running the exe at `path`, if one is.
pub fn pidOfExe(gpa: std.mem.Allocator, path: []const u8) error{ OutOfMemory, Unexpected }!?u32 {
    const name = std.fs.path.basename(path);
    var all = try os.process.Processes.init();
    defer all.deinit();
    while (all.next()) |p| {
        if (!std.ascii.eqlIgnoreCase(p.name, name)) continue;
        const image = os.process.imagePathAlloc(gpa, p.pid) catch continue;
        defer gpa.free(image);
        if (os.path.same(image, path)) return p.pid;
    }
    return null;
}

fn runtimeName(arch: inject.Arch) []const u8 {
    return std.mem.span(switch (arch) {
        .x86 => L.runtimeX86,
        .x64 => L.runtimeX64,
    });
}

/// What a game's started with.
pub const With = struct {
    console: bool = false,
    plugins: L.PluginsFrom = .anywhere,
};

/// Where the runtime is, and the daemon's pipe it joins on.
pub const Loader = struct {
    gpa: std.mem.Allocator,
    bin: []const u8,
    pipe: []const u8,

    /// What games load the runtime from, so it can be built again while they run.
    copies: *Copies,

    /// Loads the runtime into `pid` and starts it. Unloads a running one first.
    pub fn load(l: Loader, pid: u32, how: How, with: With) Error!C.Injected {
        const p = inject.Process.open(pid) catch |err| return mapped(err);
        defer p.close();
        return l.into(p, how, with);
    }

    /// Loads the runtime in `pid` again, going on from where it was. `NotOurs` if it isn't in.
    pub fn reload(l: Loader, pid: u32, with: With) Error!C.Injected {
        const p = inject.Process.open(pid) catch |err| return mapped(err);
        defer p.close();
        if ((p.findModule(runtimeName(p.arch)) catch |err| return mapped(err)) == null) return error.NotOurs;
        return l.into(p, .running, with);
    }

    fn into(l: Loader, p: inject.Process, how: How, with: With) Error!C.Injected {
        const gpa = l.gpa;
        const name = runtimeName(p.arch);
        const reloaded = how == .running and (p.findModule(name) catch |err| return mapped(err)) != null;
        var unloaded: L.Unload = .{};
        if (reloaded) try unloadFrom(gpa, p, name, &unloaded);
        // It may still be reading its argument if it timed out
        var reading = false;
        defer if (unloaded.handover != 0 and !reading) p.free(@intCast(unloaded.handover));

        var init: L.Init = .{ .console = with.console, .pluginsFrom = with.plugins, .early = how != .running, .handover = unloaded.handover };
        if (how == .held) init.held = how.held;
        if ((std.unicode.calcUtf16LeLen(l.pipe) catch return error.Failed) >= init.pipe.len) return error.Failed;
        _ = std.unicode.utf8ToUtf16Le(&init.pipe, l.pipe) catch return error.Failed;

        const stem = name[0 .. name.len - ".dll".len];
        const pdb = std.fmt.allocPrint(gpa, "{s}.pdb", .{stem}) catch return error.Failed;
        defer gpa.free(pdb);
        const copy = l.copies.of(l.bin, &.{ name, pdb }, stem) catch |err| {
            log.warn("can't copy the runtime from {s}: {t}", .{ l.bin, err });
            return error.Failed;
        };
        const path = std.fs.path.join(gpa, &.{ copy, name }) catch return error.Failed;
        defer gpa.free(path);
        (switch (how) {
            .running, .held => p.load(gpa, path),
            .starting => p.loadStarting(gpa, path),
        }) catch |err| return mapped(err);
        // Not by name, as a proxy may have loaded another
        const base = (p.findModuleAt(path) catch |err| return mapped(err)) orelse return error.Failed;
        const start = p.findExport(gpa, base, std.mem.span(L.initExport)) catch |err| return mapped(err);
        const at = p.put(std.mem.asBytes(&init)) catch |err| return mapped(err);
        // It copies its argument before returning
        defer if (!reading) p.free(at);
        const code = p.call(start, at) catch |err| {
            reading = err == error.TimedOut;
            return mapped(err);
        };
        switch (code) {
            0 => {},
            // A proxy got it in first, and keeps it loaded
            L.alreadyIn => p.unloadModule(gpa, base) catch |err| return mapped(err),
            else => return error.Failed,
        }
        return .{ .pid = p.pid, .arch = switch (p.arch) {
            .x86 => .x86,
            .x64 => .x64,
        }, .reloaded = reloaded };
    }

    /// Starts `exe` in its folder with Wraith attached before its code runs. Stops it if that fails.
    pub fn launch(l: Loader, exe: []const u8, args: []const []const u8, with: With) Error!C.Injected {
        if (!std.fs.path.isAbsolute(exe)) return error.NotFound;
        const game = os.process.spawn(l.gpa, exe, args, .{ .detached = true, .cwd = std.fs.path.dirname(exe), .paused = true }) catch |err| return switch (err) {
            error.NotFound => error.NotFound,
            else => error.Failed,
        };
        defer game.close();
        return l.held(game, with) catch |err| {
            game.kill();
            return err;
        };
    }

    fn held(l: Loader, game: os.process.Spawned, with: With) Error!C.Injected {
        const p = inject.Process.open(game.pid) catch |err| return mapped(err);
        defer p.close();
        const at_entry = p.holdAtEntry() catch |err| return mapped(err);
        game.go();
        defer p.release(at_entry);
        p.waitModule("kernel32.dll") catch |err| return mapped(err);
        return l.into(p, .{ .held = at_entry }, with);
    }

    /// Starts it with `start`, waits for `w` to see it, then attaches. Null if `stop` is set first.
    pub fn watch(l: Loader, w: *Watch, start: W.Start, with: With, stop: anytype) Error!?C.Injected {
        try l.startPlain(start, &.{});
        return l.next(w, with, stop, null);
    }

    /// As the player would, without Wraith: by its store's link, or an exe with `args`.
    pub fn startPlain(l: Loader, start: W.Start, args: []const []const u8) Error!void {
        switch (start.get() orelse return) {
            .store => |store| os.process.open(l.gpa, store.slice()) catch |err| return switch (err) {
                error.NotFound => error.NotFound,
                else => error.Failed,
            },
            .exe => |path| {
                const exe = path.slice();
                const s = os.process.spawn(l.gpa, exe, args, .{ .detached = true, .cwd = std.fs.path.dirname(exe) }) catch |err| return switch (err) {
                    error.NotFound => error.NotFound,
                    else => error.Failed,
                };
                s.close();
            },
            .none => {},
        }
    }

    /// If the game closes soon after attaching, its store may have restarted it, so attaches to the new one, up to a few times.
    /// `w` is from before `pid` started, so one that starts at any time since is seen.
    pub fn follow(l: Loader, w: *Watch, pid: u32, with: With, stop: anytype) void {
        var last = pid;
        for (0..max_restarts) |_| {
            w.ignore(last) catch return;
            if (!exitsSoon(last, restart_window_ms, stop)) return;
            const got = (l.next(w, with, stop, restart_start_ms) catch |err| return log.warn("can't attach to what {d} started over as: {t}", .{ last, err })) orelse return;
            last = got.pid;
        }
    }

    /// The next to start that it gets into. Null if stopped first, or if none starts within `timeout_ms`.
    fn next(l: Loader, w: *Watch, with: With, stop: anytype, timeout_ms: ?u32) Error!?C.Injected {
        var waited: u32 = 0;
        while (!stop.stopped()) {
            if (w.poll() catch return error.Failed) |pid| {
                if (l.loadRetrying(pid, with, stop)) |got| return got else |err| {
                    // Already closed, like a launcher that started the game
                    if (!os.process.exitsWithin(pid, 0)) return err;
                    w.ignore(pid) catch return error.Failed;
                    continue;
                }
            }
            os.thread.sleepMs(poll_ms);
            waited += poll_ms;
            if (timeout_ms) |t| if (waited >= t) return null;
        }
        return null;
    }

    /// Retries while the process is starting. Later tries don't count as early, as it may be rendering by then.
    fn loadRetrying(l: Loader, pid: u32, with: With, stop: anytype) Error!C.Injected {
        var waited: u32 = 0;
        var how: How = .starting;
        while (true) {
            return l.load(pid, how, with) catch |err| {
                if (waited >= retry_ms or stop.stopped() or os.process.exitsWithin(pid, retry_step_ms)) return err;
                waited += retry_step_ms;
                how = .running;
                continue;
            };
        }
    }
};

pub const How = union(enum) {
    /// Already running. Reloads Wraith if it's attached.
    running,

    /// Just started. Held paused once its loader is ready, so we load before its code runs, unless loading stalls.
    starting,

    /// Held at its entry point, so in before its own code runs.
    held: L.Held,
};

const max_restarts = 5;
const restart_window_ms = 10_000;
const restart_start_ms = 30_000;
const poll_ms = 50;
const retry_ms = 30_000;
const retry_step_ms = 500;

/// Whether `pid` ends within `ms`, unless stopped first.
fn exitsSoon(pid: u32, ms: u32, stop: anytype) bool {
    var waited: u32 = 0;
    while (waited < ms and !stop.stopped()) : (waited += 100) {
        if (os.process.exitsWithin(pid, 100)) return true;
    }
    return false;
}

/// Stops the runtime in `pid` and unloads it. `NotOurs` if it isn't in.
pub fn unload(gpa: std.mem.Allocator, pid: u32) Error!void {
    const p = inject.Process.open(pid) catch |err| return mapped(err);
    defer p.close();
    const name = runtimeName(p.arch);
    if ((p.findModule(name) catch |err| return mapped(err)) == null) return error.NotOurs;
    try unloadFrom(gpa, p, name, null);
}

/// Unloads the runtime, and returns once its code is gone. `out` gets state for the next one.
fn unloadFrom(gpa: std.mem.Allocator, p: inject.Process, name: []const u8, out: ?*L.Unload) Error!void {
    const base = (p.findModule(name) catch |err| return mapped(err)) orelse return;
    const stop = p.findExport(gpa, base, std.mem.span(L.unloadExport)) catch |err| return mapped(err);
    const at = if (out) |o| p.put(std.mem.asBytes(o)) catch |err| return mapped(err) else 0;
    const left = p.call(stop, at) catch |err| {
        // Still to be written if it timed out
        if (at != 0 and err != error.TimedOut) p.free(at);
        return mapped(err);
    };
    if (out) |o| {
        defer p.free(at);
        p.read(at, std.mem.asBytes(o)) catch |err| log.warn("can't read what Wraith left in {d}: {t}", .{ p.pid, err });
    }
    if (left != 0) log.err("Wraith left {d} bytes in {d} as it unloaded", .{ left, p.pid });
}

fn mapped(err: inject.Error) Error {
    return switch (err) {
        error.NotFound, error.Exited => error.NotFound,
        error.Denied => error.Denied,
        error.ArchMismatch => error.ArchMismatch,
        error.TimedOut => error.TimedOut,
        error.Failed, error.OutOfMemory => error.Failed,
    };
}

test "processes by name" {
    const self = std.os.windows.GetCurrentProcessId();
    var buf: [16]u8 = undefined;
    try std.testing.expectEqual(self, try pidOf(try std.fmt.bufPrint(&buf, "{d}", .{self})));
    try std.testing.expectError(error.NotFound, pidOf("no-such-game.example"));
}
