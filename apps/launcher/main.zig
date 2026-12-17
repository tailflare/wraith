//! `wraith-launcher.exe`: the player's games, using the daemon. `model` has the state, `views` the UI.
//! `--tray` starts it in the tray. Only one runs, and a second one passes on its `wraith://` link and exits.

const std = @import("std");
const os = @import("lib_os");
const window = @import("lib_window");
const core = @import("shared_core");
const App = @import("App.zig");

const HiDpi = os.sys.Win32.UI.HiDpi;
const log = std.log.scoped(.launcher);

// skry_dyn's assembly, linked whatever's used, calls back into it
comptime {
    _ = core;
}

const usage =
    \\usage: wraith-launcher [wraith://<link>] [--tray]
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
        } else {
            std.debug.print("{s}", .{usage});
            return 2;
        }
    }

    // Drawn at each monitor's own scale, so its text is sharp
    _ = HiDpi.SetProcessDpiAwarenessContext(HiDpi.DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2);

    // When started in the tray, do nothing if it's already running
    var single = try window.Single.claim(App.name) orelse return if (in_tray and link == null) 0 else handOver(init.io, link orelse "");
    defer single.release();

    const folder = try (try core.Roots.ofUser(arena)).launcher(arena);
    try App.run(init.gpa, arena, init.io, .{
        .icon = .load(std.unicode.utf8ToUtf16LeStringLiteral("WRAITH_ICON")),
        .settings = try std.fs.path.join(arena, &.{ folder, "settings.json" }),
        .hidden = in_tray,
    });
    return 0;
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
    _ = @import("Screenshots.zig");
    _ = @import("model/Calls.zig");
    _ = @import("model/Covers.zig");
    _ = @import("model/Prefs.zig");
    _ = @import("model/words.zig");
}
