//! A thread that pumps our windows' messages. `post` queues a task for it, and `run` waits for one, still answering sent messages.

const Thread = @This();

const std = @import("std");
const os = @import("lib_os");
const root = @import("root.zig");

const sys = os.sys;
const F = sys.Win32.Foundation;
const W = sys.Win32.UI.WindowsAndMessaging;
const Threading = sys.Win32.System.Threading;

/// Runs between messages, like drawing frames. Returns how many milliseconds to wait before the next.
pub const Frame = struct {
    ctx: *anyopaque,
    func: *const fn (ctx: *anyopaque) u32,
};

pub const Options = struct {
    /// Shows in debuggers.
    name: []const u8 = "Wraith windows",

    /// Its windows' icon, which it takes, even if it fails to start.
    icon: root.Icon = .{},

    frame: ?Frame = null,
};

pub const Task = struct {
    ctx: *anyopaque,
    func: *const fn (ctx: *anyopaque) void,
};

/// The class of all our windows.
pub const class_name = std.unicode.utf8ToUtf16LeStringLiteral("WraithWindow");

const wm_tasks = W.WM_APP + 1;
const wm_stop = W.WM_APP + 2;

allocator: std.mem.Allocator,
handle: F.HANDLE,

/// Message-only, there to be posted to.
control: F.HWND,

id: u32,

/// user32's `DefWindowProcW`, used as the class's proc because ours goes with this module.
default_proc: W.WNDPROC,

/// The process's, as a class can't belong to a module that may unload.
instance: F.HINSTANCE,

/// What its windows show, destroyed as it stops.
icon: root.Icon = .{},

frame: ?Frame,

/// Guards `tasks`, `spare` and `stopped`.
lock: os.sync.Mutex = .{},

tasks: std.ArrayList(Task) = .empty,

/// The last list that was run, emptied, for its room to be used again.
spare: std.ArrayList(Task) = .empty,

stopped: bool = false,

const Start = struct {
    thread: *Thread,
    ready: F.HANDLE,
    control: ?F.HWND = null,

    fn run(param: *anyopaque) callconv(.winapi) u32 {
        const s: *Start = @ptrCast(@alignCast(param));
        const t = s.thread;
        // So what it draws isn't taken for the game's
        const listed = os.thread.enlist();
        defer listed.leave();
        const control = sys.opt(W.CreateWindowExW(.{}, class_name, null, .{}, 0, 0, 0, 0, W.HWND_MESSAGE, sys.none(W.HMENU), t.instance, null));
        if (control) |c| {
            _ = root.setLong(c, .GWLP_USERDATA, @bitCast(@intFromPtr(t)));
            _ = root.setLong(c, .GWLP_WNDPROC, @bitCast(@intFromPtr(&controlProc)));
        }
        s.control = control;
        // `s` is on the starting thread's stack, gone after this
        _ = Threading.SetEvent(s.ready);
        if (control == null) return 1;
        var m: W.MSG = .{};
        const frame = t.frame orelse {
            while (@backingInt(W.GetMessageW(&m, sys.none(F.HWND), 0, 0)) > 0) {
                _ = W.TranslateMessage(&m);
                _ = W.DispatchMessageW(&m);
            }
            return 0;
        };
        // Every message waiting, then a frame, so input never waits behind frames
        while (true) {
            while (sys.ok(W.PeekMessageW(&m, sys.none(F.HWND), 0, 0, .{ .PM_REMOVE = true }))) {
                if (m.message == W.WM_QUIT) return 0;
                _ = W.TranslateMessage(&m);
                _ = W.DispatchMessageW(&m);
            }
            const wait = frame.func(frame.ctx);
            if (wait > 0) _ = W.MsgWaitForMultipleObjects(0, null, sys.of(false), wait, W.QUEUE_STATUS_FLAGS.QS_ALLINPUT);
        }
    }
};

pub fn start(allocator: std.mem.Allocator, options: Options) !*Thread {
    var icon = options.icon;
    errdefer icon.deinit();
    const Loader = sys.Win32.System.LibraryLoader;
    const user32 = sys.opt(Loader.GetModuleHandleW(std.unicode.utf8ToUtf16LeStringLiteral("user32.dll"))) orelse return error.User32NotLoaded;
    const default_proc: W.WNDPROC = @ptrCast(Loader.GetProcAddress(user32, "DefWindowProcW") orelse return error.DefWindowProcNotFound);
    const instance = sys.as(F.HINSTANCE, Loader.GetModuleHandleW(null));
    var class: W.WNDCLASSEXW = .{
        .cbSize = @sizeOf(W.WNDCLASSEXW),
        .style = .{ .CS_HREDRAW = true, .CS_VREDRAW = true },
        .lpfnWndProc = default_proc,
        .hInstance = instance,
        .hCursor = W.LoadCursorW(sys.none(F.HINSTANCE), @ptrFromInt(@as(usize, @intCast(W.IDC_ARROW)))),
        .lpszClassName = class_name,
    };
    // An earlier load of this module may have registered it
    if (W.RegisterClassExW(&class) == 0 and F.GetLastError() != .ERROR_CLASS_ALREADY_EXISTS) return error.RegisterClassFailed;

    // Nameless if this fails
    const name = std.unicode.wtf8ToWtf16LeAllocZ(allocator, options.name) catch null;
    defer if (name) |n| allocator.free(n);

    const t = try allocator.create(Thread);
    errdefer allocator.destroy(t);
    t.* = .{ .allocator = allocator, .handle = undefined, .control = undefined, .id = 0, .default_proc = default_proc, .instance = instance, .icon = icon, .frame = options.frame };
    const ready = sys.opt(Threading.CreateEventW(null, sys.of(true), sys.of(false), null)) orelse return error.CreateEventFailed;
    defer _ = F.CloseHandle(ready);
    var s: Start = .{ .thread = t, .ready = ready };
    // Not std.Thread, as its spawn fails on threads with an activation context
    var id: u32 = 0;
    const handle = sys.opt(Threading.CreateThread(null, os.thread.stack_reserve, Start.run, &s, .{ .STACK_SIZE_PARAM_IS_A_RESERVATION = true }, &id)) orelse return error.CreateThreadFailed;
    if (name) |n| _ = Threading.SetThreadDescription(handle, n);
    waitAnswering(ready);
    const control = s.control orelse {
        waitAnswering(handle);
        _ = F.CloseHandle(handle);
        return error.CreateWindowFailed;
    };
    t.handle = handle;
    t.control = control;
    t.id = id;
    return t;
}

/// Runs what's queued, then ends the thread and waits for it. Any windows left on it are destroyed.
pub fn stop(t: *Thread) void {
    _ = root.post(t.control, wm_stop, 0, 0);
    waitAnswering(t.handle);
    _ = F.CloseHandle(t.handle);
    t.lock.lock();
    t.stopped = true;
    t.tasks.deinit(t.allocator);
    t.spare.deinit(t.allocator);
    t.lock.unlock();
    t.icon.deinit();
    t.allocator.destroy(t);
}

pub fn isCurrent(t: *const Thread) bool {
    return Threading.GetCurrentThreadId() == t.id;
}

/// Runs `func(ctx)` on the thread after what's already queued.
pub fn post(t: *Thread, ctx: anytype, comptime func: fn (@TypeOf(ctx)) void) error{ OutOfMemory, Stopped }!void {
    const Wrap = struct {
        fn call(p: *anyopaque) void {
            func(@ptrCast(@alignCast(p)));
        }
    };
    {
        t.lock.lock();
        defer t.lock.unlock();
        if (t.stopped) return error.Stopped;
        try t.tasks.append(t.allocator, .{ .ctx = @ptrCast(@constCast(ctx)), .func = Wrap.call });
        // Only the first since it ran needs waking
        if (t.tasks.items.len > 1) return;
    }
    if (!root.post(t.control, wm_tasks, 0, 0)) return error.Stopped;
}

/// Runs `func(ctx)` on the thread and waits, straight away if this is it.
pub fn run(t: *Thread, ctx: anytype, comptime func: fn (@TypeOf(ctx)) void) error{ OutOfMemory, Stopped }!void {
    if (t.isCurrent()) return func(ctx);
    const Call = struct {
        ctx: @TypeOf(ctx),
        done: F.HANDLE,

        fn go(call: *@This()) void {
            func(call.ctx);
            _ = Threading.SetEvent(call.done);
        }
    };
    const done = sys.opt(Threading.CreateEventW(null, sys.of(true), sys.of(false), null)) orelse return error.OutOfMemory;
    defer _ = F.CloseHandle(done);
    var call: Call = .{ .ctx = ctx, .done = done };
    try t.post(&call, Call.go);
    waitAnswering(done);
}

fn runTasks(t: *Thread) void {
    while (true) {
        var batch = take: {
            t.lock.lock();
            defer t.lock.unlock();
            if (t.tasks.items.len == 0) return;
            const b = t.tasks;
            t.tasks = t.spare;
            t.spare = .empty;
            break :take b;
        };
        for (batch.items) |task| task.func(task.ctx);
        batch.clearRetainingCapacity();
        t.lock.lock();
        defer t.lock.unlock();
        // A task that pumps messages can have run more tasks in the middle of these, leaving their list
        if (t.spare.capacity == 0) t.spare = batch else batch.deinit(t.allocator);
    }
}

fn controlProc(hwnd: F.HWND, msg: u32, w: F.WPARAM, l: F.LPARAM) callconv(.winapi) F.LRESULT {
    const t: *Thread = @ptrFromInt(@as(usize, @bitCast(root.getLong(hwnd, .GWLP_USERDATA))));
    switch (msg) {
        wm_tasks => t.runTasks(),
        wm_stop => {
            t.runTasks();
            _ = root.setLong(hwnd, .GWLP_WNDPROC, @bitCast(@intFromPtr(t.default_proc)));
            _ = W.DestroyWindow(hwnd);
            W.PostQuitMessage(0);
        },
        else => return W.DefWindowProcW(hwnd, msg, w, l),
    }
    return @fromBackingInt(0);
}

/// Answers sent messages while waiting, as the thread may send to one of this thread's windows.
fn waitAnswering(handle: F.HANDLE) void {
    var handles = [_]F.HANDLE{handle};
    while (true) {
        const r = W.MsgWaitForMultipleObjects(1, &handles[0], sys.of(false), Threading.INFINITE, .{ .QS_SENDMESSAGE = true });
        if (@backingInt(r) != 1) return;
        // Only sent messages, as the caller pumps posted ones
        var m: W.MSG = .{};
        _ = W.PeekMessageW(&m, sys.none(F.HWND), 0, 0, .{ .PM_QS_SENDMESSAGE = true });
    }
}

const tests = struct {
    test "posting allocates no more once its lists are made" {
        var counting: std.testing.FailingAllocator = .init(std.testing.allocator, .{});
        const t = try start(counting.allocator(), .{});
        defer t.stop();
        const made = counting.allocations;
        var ran: u32 = 0;
        for (0..100) |_| try t.run(&ran, struct {
            fn go(n: *u32) void {
                n.* += 1;
            }
        }.go);
        try std.testing.expectEqual(100, ran);
        // One being filled and one being run
        try std.testing.expect(counting.allocations - made <= 2);
    }

    test "a frame loop runs between messages, tasks too, till it stops" {
        const Counted = struct {
            frames: os.atomic.Value(u32) = .init(0),

            fn frame(ctx: *anyopaque) u32 {
                const c: *@This() = @ptrCast(@alignCast(ctx));
                _ = c.frames.fetchAdd(1, .monotonic);
                return 1;
            }

            fn bump(c: *@This()) void {
                _ = c.frames.fetchAdd(1000, .monotonic);
            }
        };
        var counted: Counted = .{};
        const t = try start(std.testing.allocator, .{ .frame = .{ .ctx = &counted, .func = Counted.frame } });
        while (counted.frames.load(.monotonic) < 3) os.thread.sleepMs(1);
        try t.run(&counted, Counted.bump);
        try std.testing.expect(counted.frames.load(.monotonic) >= 1003);
        t.stop();
    }

    test "tasks run on the thread in order, and run waits" {
        const t = try start(std.testing.allocator, .{});
        defer t.stop();
        const Seen = struct {
            order: [3]u32 = @splat(0),
            n: usize = 0,
            thread: u32 = 0,
            is_ours: bool = false,

            fn add(s: *@This()) void {
                s.is_ours = os.thread.isOurs();
                s.thread = Threading.GetCurrentThreadId();
                s.n += 1;
                s.order[s.n - 1] = @intCast(s.n);
            }
        };
        var seen: Seen = .{};
        try t.post(&seen, Seen.add);
        try t.post(&seen, Seen.add);
        try t.run(&seen, Seen.add);
        try std.testing.expectEqual(3, seen.n);
        try std.testing.expectEqual([3]u32{ 1, 2, 3 }, seen.order);
        try std.testing.expectEqual(t.id, seen.thread);
        try std.testing.expect(seen.is_ours);
        try std.testing.expect(seen.thread != Threading.GetCurrentThreadId());
    }
};

test {
    _ = tests;
}
