//! Handles the game's crashes after everything else has passed on them. `wraith-helper` makes the report and asks the player. One per process.

const std = @import("std");
const builtin = @import("builtin");
const os = @import("lib_os");
const hook = @import("host_hook");
const debug = @import("host_debug");
const core = @import("shared_core");
const shared = @import("shared_crash");
const wraith = @import("wraith");
const seen = @import("seen.zig");
const reporter = @import("reporter.zig");

const Debug = os.sys.Win32.System.Diagnostics.Debug;
const log = std.log.scoped(.crash);

const State = enum(u8) { off, idle, busy };
var state: os.atomic.Value(State) = .init(.off);

/// The thread being reported, so if that crashes too it's passed straight on.
var reporting: os.atomic.Value(u32) = .init(0);

/// The next filter after ours: the one that was there, or the last one the game set. 0 is none.
var next: os.atomic.Value(usize) = .init(0);

const Filter = Debug.LPTOP_LEVEL_EXCEPTION_FILTER;

/// Keeps us first: what the game sets is who's next.
const keeping = struct {
    var on: ?*hook.Hook = null;
    var original: usize = 0;

    fn start() !void {
        const kernel32 = os.module.findBase("kernel32.dll") orelse return error.NoKernel32;
        const at = os.module.findExport(kernel32, "SetUnhandledExceptionFilter") orelse return error.NoExport;
        on = try hook.Hook.createFn(at, @intFromPtr(&detour), .{ .direct = true, .original = &original, .by = .{ .name = "Wraith" } });
    }

    fn stop() void {
        if (on) |h| _ = h.destroy();
        on = null;
    }

    fn detour(filter: ?Filter) callconv(.winapi) ?Filter {
        return @ptrFromInt(next.swap(@intFromPtr(filter), .acq_rel));
    }
};

/// `recent` and `unit`, for `shared_link`, must last until `uninstall`. Nothing is reported until `reportIn`.
pub fn install(recent: *const shared.Recent, unit: *const core.Unit) void {
    reporter.start(recent, unit) catch |err| log.warn("crashes won't be reported: {t}", .{err});
    next.store(@intFromPtr(Debug.SetUnhandledExceptionFilter(filtered)), .release);
    state.store(.idle, .release);
    keeping.start() catch |err| log.warn("crashes may skip Wraith if the game sets its own handler: {t}", .{err});
    seen.start() catch |err| log.warn("can't log faults the game handles itself: {t}", .{err});
}

/// Where this game's go, by its exe's name, as they can come before it's known which game it is.
pub fn reportIn(a: std.mem.Allocator, roots: core.Roots, exe: []const u8) !void {
    const dir = try roots.crashes(a, std.fs.path.stem(exe));
    defer a.free(dir);
    const base = try shared.baseAlloc(a, dir, exe, std.os.windows.GetCurrentProcessId());
    defer a.free(base);
    const dll = try (os.Library.containing(@ptrCast(&install)) orelse return error.NoPath).pathAlloc(a);
    defer a.free(dll);
    const name = if (builtin.cpu.arch == .x86) "wraith-helper_x86.exe" else "wraith-helper_x64.exe";
    const helper = try std.fs.path.join(a, &.{ std.fs.path.dirname(dll) orelse return error.NoPath, "utils", name });
    defer a.free(helper);
    if (!take()) return;
    defer state.store(.idle, .release);
    try reporter.reportIn(helper, base);
}

/// What the helper's window is in.
pub fn setTheme(theme: wraith.Wraith.Theme) void {
    if (!take()) return;
    defer state.store(.idle, .release);
    reporter.crash.theme = theme;
}

/// One being reported is finished first.
pub fn uninstall() void {
    seen.stop();
    // In this order, as removing ours uses functions that are hooked
    keeping.stop();
    _ = Debug.SetUnhandledExceptionFilter(@ptrFromInt(next.load(.acquire)));
    if (!take()) return;
    reporter.stop();
    state.store(.off, .release);
}

/// Waits its turn. False if it's off.
fn take() bool {
    while (true) {
        const was = state.cmpxchgStrong(.idle, .busy, .acq_rel, .acquire) orelse return true;
        if (was == .off) return false;
        os.thread.sleepMs(5);
    }
}

/// On the thread that crashed, maybe with very little stack.
fn filtered(info: *Debug.EXCEPTION_POINTERS) callconv(.winapi) i32 {
    const me = os.thread.currentId();
    const is_first = reporting.load(.acquire) != me and !reporter.isOn(me);
    // The debugger's, while someone's using it
    if (is_first and debug.debugger.crashed(info)) return Debug.EXCEPTION_CONTINUE_EXECUTION;
    if (is_first and take()) {
        defer state.store(.idle, .release);
        reporting.store(me, .release);
        defer reporting.store(0, .release);
        if (reporter.report(me, info) == .end) os.process.abort(@bitCast(@backingInt(info.ExceptionRecord.?.ExceptionCode)));
    }
    const f: ?Filter = @ptrFromInt(next.load(.acquire));
    return if (f) |after| after(info) else Debug.EXCEPTION_CONTINUE_SEARCH;
}

test {
    _ = reporter;
}
