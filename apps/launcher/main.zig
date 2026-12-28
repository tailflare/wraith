//! `wraith-launcher.exe`: the player's games, using the daemon. `--tray` starts it in the tray.
//! Only one runs. A second one passes on its link or `.wrp` and exits.

const std = @import("std");
const os = @import("lib_os");
const window = @import("lib_window");
const core = @import("shared_core");
const installing = @import("shared_install");
const Install = installing.Install;
const App = @import("App.zig");

const HiDpi = os.sys.Win32.UI.HiDpi;
const log = std.log.scoped(.launcher);

// skry_dyn's assembly, linked whatever's used, calls back into it
comptime {
    _ = core;
}

const usage =
    \\usage: wraith-launcher [wraith://<link>|<file>.wrp] [--tray]
    \\
;

pub fn main(init: std.process.Init) !u8 {
    const arena = init.arena.allocator();
    var in_tray = false;
    var link: ?[]const u8 = null;
    for ((try init.minimal.args.toSlice(arena))[1..]) |arg| {
        if (std.mem.eql(u8, arg, "--tray")) {
            in_tray = true;
        } else if (std.ascii.startsWithIgnoreCase(arg, "wraith:") and link == null) {
            link = arg;
        } else if (std.ascii.endsWithIgnoreCase(arg, ".wrp") and link == null) {
            // The running launcher may be in another folder
            link = std.Io.Dir.cwd().realPathFileAlloc(init.io, arg, arena) catch arg;
        } else {
            std.debug.print("{s}", .{usage});
            return 2;
        }
    }

    // Drawn at each monitor's own scale, so its text is sharp
    _ = HiDpi.SetProcessDpiAwarenessContext(HiDpi.DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2);

    // When started in the tray, do nothing if it's already running
    var single = try window.Single.claim(App.name) orelse return if (in_tray and link == null) 0 else handOver(init.io, link orelse "");
    openFiles(arena, init.io) catch |err| log.warn("can't have .wrp files open here: {t}", .{err});
    const folder = try (try core.Roots.ofUser(arena)).launcher(arena);
    const restart = App.run(init.gpa, arena, init.io, .{
        .icon = .load(std.unicode.utf8ToUtf16LeStringLiteral("WRAITH_ICON")),
        .settings = try std.fs.path.join(arena, &.{ folder, "settings.json" }),
        .hidden = in_tray and link == null,
        .link = link,
    }) catch |err| {
        single.release();
        return err;
    };
    single.release();
    if (restart) |r| try startNewer(arena, init.io, r);
    return 0;
}

/// Has `.wrp` files open in an installed Wraith, for one installed before setup did.
fn openFiles(arena: std.mem.Allocator, io: std.Io) !void {
    const bin = std.fs.path.dirname(try os.Library.pathAlloc(null, arena)) orelse return;
    const install = try Install.of(arena, io, bin) orelse return;
    try (installing.desktop.Files{}).registerFirst(arena, try install.entry(arena));
}

/// The version that's just been installed, once the old daemon's gone, as this one would start it.
fn startNewer(arena: std.mem.Allocator, io: std.Io, r: App.Restart) !void {
    const bin = std.fs.path.dirname(try os.Library.pathAlloc(null, arena)) orelse return;
    const install = try Install.of(arena, io, bin) orelse return;
    if (r.daemon) |pid| if (!os.process.exitsWithin(pid, 30_000)) log.warn("the old daemon didn't end", .{});
    const args: []const []const u8 = if (r.hidden) &.{"--tray"} else &.{};
    const started = try os.process.spawn(arena, try install.entry(arena), args, .{ .detached = true });
    started.close();
}

/// To the running launcher, which comes to the front. It may still be starting.
fn handOver(io: std.Io, link: []const u8) u8 {
    for (0..20) |_| {
        if (window.Single.handOver(App.name, link)) return 0;
        io.sleep(.fromMilliseconds(250), .awake) catch {};
    }
    log.err("the running launcher didn't answer", .{});
    return 1;
}

test {
    _ = App;
    _ = @import("Desktop.zig");
    _ = @import("Screenshots.zig");
    _ = @import("model/Calls.zig");
    _ = @import("model/Covers.zig");
    _ = @import("model/Plugins.zig");
    _ = @import("model/Prefs.zig");
    _ = @import("model/words.zig");
    _ = @import("views/Starting.zig");
    _ = @import("model/Updates.zig");
}
