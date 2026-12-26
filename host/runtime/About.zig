//! `Wraith.About`: where Wraith is running. Only the theme and engine change.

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

/// The engine a plugin said, over the install's. Its text stays in `engine_texts`.
engine: ?W.EngineInfo = null,

engine_texts: std.ArrayList([]u8) = .empty,

/// For `engine_texts`.
heap: std.mem.Allocator,

lock: os.sync.Mutex = .{},

/// Its text is put in `a`, for an arena.
pub fn init(a: std.mem.Allocator) !About {
    const ours = os.Library.containing(@ptrCast(&init)) orelse return error.Unexpected;
    const runtime = try ours.pathAlloc(a);
    return .{
        .started = usage.timing.now(),
        .heap = usage.heap.named("about"),
        .said = .{
            .version = .from(build_info.version),
            .uptime = 0,
            .runtime = .from(runtime),
            .base = @bitCast(@backingInt(ours.module)),
            .exe = .from(try os.Library.pathAlloc(null, a)),
            .addressSpace = try os.memory.addressSpace(),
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

pub fn get(b: *About) W.About {
    var out = b.said;
    out.uptime = (usage.timing.now() -| b.started) / std.time.ns_per_ms;
    b.lock.lock();
    defer b.lock.unlock();
    if (b.engine) |e| if (out.install.get()) |in| {
        var with = in;
        with.engine = .from(e);
        out.install = .from(with);
    };
    return out;
}

/// Copies `engine`, till `deinit`.
pub fn setEngine(b: *About, engine: W.EngineInfo) error{OutOfMemory}!void {
    const parts = [_][]const u8{ engine.id.slice(), engine.label.slice(), engine.variant.optional() orelse "", engine.version.optional() orelse "", engine.file.optional() orelse "" };
    const gpa = b.heap;
    const text = try std.mem.concat(gpa, u8, &parts);
    errdefer gpa.free(text);
    var at: usize = 0;
    var slices: [parts.len][]const u8 = undefined;
    for (parts, &slices) |part, *slice| {
        slice.* = text[at..][0..part.len];
        at += part.len;
    }
    const copy: W.EngineInfo = .{
        .id = .from(slices[0]),
        .label = .from(slices[1]),
        .variant = .from(if (engine.variant.optional() != null) slices[2] else null),
        .version = .from(if (engine.version.optional() != null) slices[3] else null),
        .file = .from(if (engine.file.optional() != null) slices[4] else null),
    };
    b.lock.lock();
    defer b.lock.unlock();
    try b.engine_texts.append(gpa, text);
    b.engine = copy;
}

pub fn deinit(b: *About) void {
    const gpa = b.heap;
    for (b.engine_texts.items) |t| gpa.free(t);
    b.engine_texts.deinit(gpa);
    b.* = undefined;
}
