//! Reports the game's crashes after every other handler has passed on them, with `wraith-helper`. One per process.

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
const Threading = os.sys.Win32.System.Threading;
const HANDLE = os.sys.Win32.Foundation.HANDLE;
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

/// Reports the game ending itself with a code only a crash has, as `abort` does. `ExitProcess` first ends the other threads, with no process, so it's reported then.
const exits = struct {
    var on: ?*hook.Hook = null;
    var original: usize = 0;

    /// Once, as the reporting thread is gone after.
    var reported: os.atomic.Value(bool) = .init(false);

    fn start() !void {
        const ntdll = os.module.findBase("ntdll.dll") orelse return error.NoNtdll;
        const at = os.module.findExport(ntdll, "NtTerminateProcess") orelse return error.NoExport;
        reported.store(false, .release);
        on = try hook.Hook.createFn(at, @intFromPtr(&detour), .{ .direct = true, .original = &original, .by = .{ .name = "Wraith" } });
    }

    fn stop() void {
        if (on) |h| _ = h.destroy();
        on = null;
    }

    fn detour(process: HANDLE, code: i32) callconv(.winapi) i32 {
        if (code != 0 and (os.sys.isNull(process) or Threading.GetProcessId(process) == Threading.GetCurrentProcessId())) ending(@bitCast(code));
        return @as(*const fn (HANDLE, i32) callconv(.winapi) i32, @ptrFromInt(original))(process, code);
    }

    /// `abort`'s, or an exception's. Any other is the game's own to pick, and some end with 1 every time. The last ones are small negative numbers.
    fn isCrash(code: u32) bool {
        return code == 3 or (code >= 0x8000_0000 and code < 0xFFFF_0000);
    }

    /// Reported where it's called from, unless it's Wraith ending the game after a crash.
    fn ending(code: u32) void {
        const me = os.thread.currentId();
        if (reporting.load(.acquire) == me or reporter.isOn(me) or reported.swap(true, .acq_rel)) return;
        if (!isCrash(code)) return log.info("the game ended itself with code {d}", .{@as(i32, @bitCast(code))});
        if (!take()) return;
        defer state.store(.idle, .release);
        // What the game caught before, as it's in the report's log
        seen.flush();
        reporting.store(me, .release);
        defer reporting.store(0, .release);
        var context: Debug.CONTEXT align(16) = std.mem.zeroes(Debug.CONTEXT);
        Debug.RtlCaptureContext(&context);
        var record: Debug.EXCEPTION_RECORD = std.mem.zeroes(Debug.EXCEPTION_RECORD);
        record.ExceptionCode = @fromBackingInt(@bitCast(shared.ended_code));
        record.ExceptionFlags = 1;
        record.NumberParameters = 1;
        record.ExceptionInformation[0] = code;
        var info: Debug.EXCEPTION_POINTERS = .{ .ExceptionRecord = &record, .ContextRecord = &context };
        _ = reporter.report(me, &info);
    }
};

/// All of them, `unit` for `shared_link`, must last until `uninstall`. Nothing is reported until `reportIn`.
pub fn install(recent: *const shared.Recent, details: *const shared.Details, unit: *const core.Unit) void {
    reporter.start(recent, details, unit) catch |err| log.warn("crashes won't be reported: {t}", .{err});
    next.store(@intFromPtr(Debug.SetUnhandledExceptionFilter(filtered)), .release);
    state.store(.idle, .release);
    keeping.start() catch |err| log.warn("crashes may skip Wraith if the game sets its own handler: {t}", .{err});
    exits.start() catch |err| log.warn("the game ending itself won't be reported: {t}", .{err});
    seen.start() catch |err| log.warn("can't log faults the game handles itself: {t}", .{err});
}

/// Where this game's go, by its exe's name, as they can come before it's known which game it is. `bin` has the helper.
pub fn reportIn(a: std.mem.Allocator, roots: core.Roots, exe: []const u8, bin: []const u8) !void {
    const dir = try roots.crashes(a, std.fs.path.stem(exe));
    defer a.free(dir);
    const base = try shared.baseAlloc(a, dir, exe, std.os.windows.GetCurrentProcessId());
    defer a.free(base);
    const name = if (builtin.cpu.arch == .x86) "wraith-helper_x86.exe" else "wraith-helper_x64.exe";
    const helper = try std.fs.path.join(a, &.{ bin, "utils", name });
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
    exits.stop();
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

const tests = struct {
    test "only a crash's codes are one" {
        for ([_]u32{ 3, 0x8000_0003, 0xC000_0005, 0xC000_0409, 0xE06D_7363 }) |code| try std.testing.expect(exits.isCrash(code));
        for ([_]u32{ 0, 1, 2, 259, @bitCast(@as(i32, -1)) }) |code| try std.testing.expect(!exits.isCrash(code));
    }
};

test {
    _ = tests;
    _ = reporter;
    _ = seen;
}
