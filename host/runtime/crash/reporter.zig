//! Tells `wraith-helper` about a crash over a pipe. All is set up ahead, with memory from Windows, as the process may be broken by then.

const std = @import("std");
const os = @import("lib_os");
const core = @import("shared_core");
const shared = @import("shared_crash");
const wraith = @import("wraith");
const skry_rt = @import("skry_rt");
const rt = @import("skry_rt_zig");
const L = @import("shared_link").Link;

const Debug = os.sys.Win32.System.Diagnostics.Debug;
const M = os.sys.Win32.UI.WindowsAndMessaging;

/// Only one thread at a time uses it.
var memory: std.heap.ArenaAllocator = .init(std.heap.page_allocator);

/// What the helper is sent, filled in ahead of time.
pub var crash: L.Crash = undefined;

var helper_exe: []const u8 = "";
var after: L.AfterCrash = .handBack;

var runtime: rt.Runtime = .none;
var line: *core.Line = undefined;
var helper: L.Helper = .none;

/// The helper's process, once it's started.
var helper_pid: u32 = 0;

/// The helper's end of the pipe, until it starts.
var theirs: ?os.pipe.End = null;

var thread: ?os.thread.Thread = null;
var thread_id: os.atomic.Value(u32) = .init(0);
var stopping: os.atomic.Value(bool) = .init(false);

/// There's one to tell of, or it's `stopping`.
var wake: os.sync.Signal = .{};

/// It's been told of, and `after`'s set.
var told: os.sync.Signal = .{};

pub fn start(recent: *const shared.Recent, details: *const shared.Details, unit: *const core.Unit) !void {
    const a = memory.allocator();
    crash = .{ .pid = std.os.windows.GetCurrentProcessId(), .thread = 0, .pointers = 0, .recent = @intFromPtr(recent), .details = @intFromPtr(details), .path = .from(""), .theme = .neon };
    errdefer _ = memory.reset(.free_all);
    runtime = .from(try skry_rt.Runtime.create(a));
    errdefer runtime.drop();
    var both = try os.pipe.pair(a);
    errdefer both.theirs.close();
    // Only this module's threads use it, one at a time, so its locks never wait
    line = core.Line.create(a, std.Io.Threaded.global_single_threaded.io(), runtime, both.ours, unit) catch |err| {
        both.ours.deinit();
        return err;
    };
    errdefer line.destroy();
    const pair = try line.peer.client(unit.decl("Wraith.Link.Helper"));
    helper = .{ .self = @ptrFromInt(@as(usize, @intCast(pair.self))), .table = @ptrFromInt(@as(usize, @intCast(pair.table))) };
    stopping.store(false, .release);
    thread = try os.thread.spawn("Wraith crashes", {}, run);
    theirs = both.theirs;
}

/// Ends the helper too. Nothing if it never started.
pub fn stop() void {
    const t = thread orelse return;
    stopping.store(true, .release);
    wake.set();
    t.join();
    thread = null;
    thread_id.store(0, .release);
    line.destroy();
    runtime.drop();
    if (theirs) |end| end.close();
    theirs = null;
    helper_exe = "";
    _ = memory.reset(.free_all);
}

/// `exe` reports them at `path`, less their files' extensions. Both are copied.
pub fn reportIn(exe: []const u8, path: []const u8) !void {
    const a = memory.allocator();
    crash.path = .from(try a.dupe(u8, path));
    helper_exe = try a.dupe(u8, exe);
}

/// Whether `id` is the reporting thread, which can't report itself.
pub fn isOn(id: u32) bool {
    return thread_id.load(.acquire) == id;
}

/// On the thread that crashed, which waits for what the player wants.
pub fn report(id: u32, info: *Debug.EXCEPTION_POINTERS) L.AfterCrash {
    if (thread == null or helper_exe.len == 0) return .handBack;
    if (theirs) |end| {
        // Here, as this thread may have the process's heap locked, which starting one takes
        const process = os.process.spawn(memory.allocator(), helper_exe, &.{}, .{ .detached = true, .stdio = end }) catch return .handBack;
        helper_pid = process.pid;
        process.close();
        end.close();
        theirs = null;
    }
    // Else its window can't have the focus, as the game does
    _ = M.AllowSetForegroundWindow(helper_pid);
    crash.thread = id;
    crash.pointers = @intFromPtr(info);
    wake.set();
    _ = told.wait(null);
    return after;
}

fn run(_: void) void {
    thread_id.store(os.thread.currentId(), .release);
    // Make this thread's thread-locals now, as the heaps may be locked later
    skry_rt.letGo();
    while (true) {
        _ = wake.wait(null);
        if (stopping.load(.acquire)) return;
        after = tell() catch .handBack;
        told.set();
    }
}

fn tell() !L.AfterCrash {
    const asked = helper.reportCrash(crash);
    if (asked.table == null) return error.OutOfMemory;
    defer asked.drop();
    while (!asked.settled()) line.step() catch {
        // Fails it, and any after
        line.peer.close();
        break;
    };
    var answer: L.AfterCrash = undefined;
    try asked.take(&answer);
    return answer;
}

const tests = struct {
    const testing = std.testing;

    test "a helper that dies, or won't start, hands crashes back" {
        const recent: shared.Recent = .{};
        const details: shared.Details = .{};
        var unit = try @import("shared_link").unit(testing.allocator);
        defer unit.deinit();
        var info: Debug.EXCEPTION_POINTERS = .{};
        const windows = (try os.process.envAlloc(testing.allocator, "SystemRoot")).?;
        defer testing.allocator.free(windows);
        const ends = try std.fs.path.join(testing.allocator, &.{ windows, "System32", "whoami.exe" });
        defer testing.allocator.free(ends);
        for (0..2) |_| {
            try start(&recent, &details, &unit);
            defer stop();
            try testing.expectEqual(.handBack, report(1, &info));
            try reportIn("C:\\example\\none.exe", "C:\\example\\crash");
            try testing.expectEqual(.handBack, report(1, &info));
            try testing.expect(theirs != null);
            try reportIn(ends, "C:\\example\\crash");
            try testing.expectEqual(.handBack, report(1, &info));
            try testing.expectEqual(null, theirs);
            // The next crash too
            try testing.expectEqual(.handBack, report(1, &info));
        }
    }
};

test {
    _ = tests;
}
