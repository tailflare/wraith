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
    const runtime = try ours.pathAlloc(a);
    return .{
        .started = usage.timing.now(),
        .said = .{
            .version = .from(build_info.version),
            .uptime = 0,
            .runtime = .from(runtime),
            .base = @bitCast(@backingInt(ours.module)),
            .exe = .from(try os.Library.pathAlloc(null, a)),
            .install = .from(null),
            .roaming = .empty,
            .local = .empty,
            .devPlugins = .empty,
            // Till the daemon says, as a proxy loads it from there
            .bin = .from(std.fs.path.dirname(runtime) orelse "."),
        },
    };
}

/// Sets what joining found. `install`, `roots` and `bin` have to outlive this.
pub fn joined(b: *About, a: std.mem.Allocator, install: W.Install, roots: core.Roots, bin: []const u8) !void {
    b.said.install = .from(install);
    b.said.bin = .from(bin);
    b.said.roaming = .from(roots.roaming);
    b.said.local = .from(roots.local);
    b.said.devPlugins = .from(try roots.devPlugins(a));
}

pub fn get(b: *const About) W.About {
    var out = b.said;
    out.uptime = (usage.timing.now() -| b.started) / std.time.ns_per_ms;
    return out;
}
