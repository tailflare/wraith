//! `wraith-daemon`: runs in the background for each user. Tracks games, attaches Wraith and manages plugins. Exits if one is already running.
//! `wraith-daemon [--name <pipe>] [--home <folder>] [--idle-ms <ms>]`

const std = @import("std");
const os = @import("lib_os");
const build_info = @import("build_info");
const core = @import("shared_core");
const Log = @import("shared_log");
const Install = @import("shared_install").Install;
const Daemon = @import("Daemon.zig");

pub const std_options: std.Options = .{ .log_level = .info, .logFn = Log.fromStd };

// skry_dyn's assembly, linked whatever's used, calls back into it
comptime {
    _ = @import("shared_core");
}

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const a = init.arena.allocator();
    var args = try init.minimal.args.iterateAllocator(a);
    _ = args.skip();
    var name: ?[]const u8 = null;
    var home: ?[]const u8 = null;
    var idle_ms: u32 = 30_000;
    while (args.next()) |arg| {
        if (std.mem.eql(u8, arg, "--name")) {
            name = args.next() orelse return usage();
        } else if (std.mem.eql(u8, arg, "--home")) {
            home = args.next() orelse return usage();
        } else if (std.mem.eql(u8, arg, "--idle-ms")) {
            idle_ms = std.fmt.parseInt(u32, args.next() orelse return usage(), 10) catch return usage();
        } else return usage();
    }
    const bin = std.fs.path.dirname(try os.Library.pathAlloc(null, a)) orelse ".";
    const install: ?Install = try .of(a, init.io, bin);
    const daemon = Daemon.create(gpa, .{
        .name = name orelse try core.daemon.pipeName(a),
        .roots = if (home) |h| .in(h) else try .ofUser(a),
        .bin = bin,
        .install = install,
        .idle_ms = idle_ms,
    }) catch |err| switch (err) {
        // Another's serving this user
        error.Taken => return,
        else => |e| return e,
    };
    Log.for_std.store(&daemon.logged, .release);
    openLog(a, daemon) catch |err| std.log.scoped(.daemon).warn("can't write the log to a file: {t}", .{err});
    std.log.scoped(.daemon).info("Wraith {s} started", .{build_info.version});
    daemon.run();
    const moving = a.dupe(Daemon.Moving, daemon.moving.items) catch &.{};
    Log.for_std.store(null, .release);
    daemon.destroy();
    if (install) |i| try moveGames(a, init.io, i, moving);
}

/// `wraith-daemon-<pid>.log` in `Roots.logs`.
fn openLog(a: std.mem.Allocator, daemon: *Daemon) !void {
    const pid = std.os.windows.GetCurrentProcessId();
    const name = try std.fmt.allocPrint(a, "wraith-daemon-{d}.log", .{pid});
    const heading = try std.fmt.allocPrint(a, "wraith-daemon (pid {d})", .{pid});
    try daemon.logged.openFile(try daemon.options.roots.logs(a, null), name, heading);
}

/// Games onto the version that's just been installed, whose first call starts its daemon.
fn moveGames(a: std.mem.Allocator, io: std.Io, install: Install, moving: []const Daemon.Moving) !void {
    const exe = try std.fs.path.join(a, &.{ try install.bin(a, io) orelse return, "wraith.exe" });
    for (moving) |m| {
        const pid = try std.fmt.allocPrint(a, "{d}", .{m.pid});
        const args: []const []const u8 = &.{ "--quiet", "inject", pid, "--plugins", @tagName(m.with.plugins), "--console" };
        const started = os.process.spawn(a, exe, args[0..if (m.with.console) 6 else 5], .{ .detached = true }) catch continue;
        started.close();
    }
}

fn usage() void {
    std.debug.print("usage: wraith-daemon [--name <pipe>] [--home <folder>] [--idle-ms <ms>]\n", .{});
    std.process.exit(2);
}

test {
    _ = Daemon;
    _ = @import("Names.zig");
    _ = @import("inject.zig");
}
