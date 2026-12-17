//! `Wraith.About`: where Wraith is running. Set before plugins start. Only the theme changes later.

const std = @import("std");
const os = @import("lib_os");
const usage = @import("lib_usage");
const wraith = @import("wraith");
const W = wraith.Wraith;
const core = @import("shared_core");
const build_info = @import("build_info");

const About = @This();

started: u64,
said: W.About,

/// The player's theme, from the daemon.
theme: os.atomic.Value(W.Theme) = .init(.neon),

/// Its text is put in `a`, for an arena.
pub fn init(a: std.mem.Allocator) !About {
    const ours = os.Library.containing(@ptrCast(&init)) orelse return error.Unexpected;
    return .{ .started = usage.timing.now(), .said = .{
        .version = .from(build_info.version),
        .uptime = 0,
        .runtime = .from(try ours.pathAlloc(a)),
        .base = @bitCast(@backingInt(ours.module)),
        .exe = .from(try os.Library.pathAlloc(null, a)),
        .install = .from(null),
        .roaming = .empty,
        .local = .empty,
        .devPlugins = .empty,
    } };
}

/// Sets what joining found. `install` and `roots` have to outlive this.
pub fn joined(b: *About, a: std.mem.Allocator, install: W.Install, roots: core.Roots) !void {
    b.said.install = .from(install);
    b.said.roaming = .from(roots.roaming);
    b.said.local = .from(roots.local);
    b.said.devPlugins = .from(try roots.devPlugins(a));
}

pub fn get(b: *const About) W.About {
    var out = b.said;
    out.uptime = (usage.timing.now() -| b.started) / std.time.ns_per_ms;
    return out;
}
