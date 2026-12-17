//! Window subclassing that's safe to remove even if someone else subclassed after us.

const Subclass = @This();

const std = @import("std");
const os = @import("lib_os");
const windows = @import("root.zig");
const stubs = @import("stub.zig");

const sys = os.sys;
const F = sys.Win32.Foundation;
const W = sys.Win32.UI.WindowsAndMessaging;
const Atomic = os.atomic.Value;
const log = std.log.scoped(.window);

const Handle = windows.Handle;
const Message = windows.Message;
const Handler = windows.Handler;

allocator: std.mem.Allocator,
window: Handle,
handler: Handler,
stub: usize,

/// Sees keys as they leave the thread's message queue, for loops that don't dispatch them, like XNA's. Null if not hooked.
hook: ?W.HHOOK = null,

/// The last key the hook passed on, so the window proc doesn't pass it on again. Window thread only.
queued: Queued = .{},

const Queued = struct {
    set: bool = false,
    msg: u32 = 0,
    wparam: usize = 0,
    lparam: isize = 0,
    time: u32 = 0,

    fn matches(q: *const Queued, msg: u32, wparam: usize, lparam: isize) bool {
        return q.set and q.msg == msg and q.wparam == wparam and q.lparam == lparam and
            @as(u32, @bitCast(W.GetMessageTime())) == q.time;
    }
};

const uninstall_timeout_ms = 2000;

/// What the queue hook looks windows up in. Few, since it's one subclass a window.
var hooked: [8]Atomic(?*Subclass) = @splat(.init(null));

/// Queue hook calls under way, so uninstalling waits for them.
var hook_calls: Atomic(u32) = .init(0);

fn procOf(window: Handle) isize {
    return windows.getLong(window, .GWLP_WNDPROC);
}

/// `handler` runs on the window's thread.
pub fn install(allocator: std.mem.Allocator, hwnd: Handle, handler: Handler) !*Subclass {
    const user32 = os.module.findBase("user32.dll") orelse return error.User32NotLoaded;
    const forward = os.module.findExport(user32, "CallWindowProcW") orelse return error.User32NotLoaded;

    const original = procOf(hwnd);
    if (original == 0) return error.NoWindowProc;

    const self = try allocator.create(Subclass);
    errdefer allocator.destroy(self);

    // Leaked on purpose so the DLL can unload while others still point at the stub
    const page = try os.memory.allocAny(stubSize());
    const stub = @intFromPtr(page.ptr);
    const template: [*]const u8 = @ptrCast(stubs.template.start);
    @memcpy(page[0..stubSize()], template[0..stubSize()]);

    self.* = .{ .allocator = allocator, .window = hwnd, .handler = handler, .stub = stub };
    slot(stub, .context).* = @intFromPtr(self);
    slot(stub, .original).* = @bitCast(original);
    slot(stub, .forward).* = forward;
    slot(stub, .handler).* = @intFromPtr(&handle);

    const previous = windows.setLong(hwnd, .GWLP_WNDPROC, @bitCast(stub));
    if (procOf(hwnd) != @as(isize, @bitCast(stub))) {
        os.memory.free(page);
        return error.SubclassFailed;
    }
    // Someone subclassed between our read and write, so chain to them
    if (previous != original) @atomicStore(usize, slot(stub, .original), @bitCast(previous), .seq_cst);

    log.debug("subclassed window 0x{x}", .{@backingInt(hwnd)});
    self.hookQueue();
    return self;
}

/// Keys from the window thread's queue, whether or not they're dispatched.
fn hookQueue(self: *Subclass) void {
    const slot_at = for (&hooked) |*h| {
        if (h.cmpxchgStrong(null, self, .acq_rel, .acquire) == null) break h;
    } else return log.debug("no room to hook window 0x{x}'s queue", .{@backingInt(self.window)});
    self.hook = sys.opt(W.SetWindowsHookExW(.WH_GETMESSAGE, &queueHook, sys.none(F.HINSTANCE), windows.threadOf(self.window)));
    if (self.hook == null) {
        slot_at.store(null, .release);
        log.debug("couldn't hook window 0x{x}'s queue, so keys it doesn't dispatch go unseen", .{@backingInt(self.window)});
    }
}

fn unhookQueue(self: *Subclass) bool {
    for (&hooked) |*h| _ = h.cmpxchgStrong(self, null, .acq_rel, .acquire);
    if (self.hook) |h| _ = W.UnhookWindowsHookEx(h);
    self.hook = null;
    var waited: u32 = 0;
    while (hook_calls.load(.seq_cst) != 0) : (waited += 1) {
        if (waited >= uninstall_timeout_ms) return false;
        os.thread.sleepMs(1);
    }
    return true;
}

/// Keyboard messages, from a key going down to the characters it makes.
fn isKey(msg: u32) bool {
    return msg >= W.WM_KEYDOWN and msg <= W.WM_UNICHAR;
}

/// Runs on the window's thread before its loop gets a message. Blocked ones become `WM_NULL`.
fn queueHook(code: i32, wparam: F.WPARAM, lparam: F.LPARAM) callconv(.winapi) F.LRESULT {
    _ = hook_calls.fetchAdd(1, .seq_cst);
    defer _ = hook_calls.fetchSub(1, .seq_cst);
    if (code == W.HC_ACTION and @backingInt(wparam) & 1 != 0) {
        const m: *W.MSG = @ptrFromInt(@as(usize, @bitCast(@backingInt(lparam))));
        if (isKey(m.message)) for (&hooked) |*h| {
            const self = h.load(.acquire) orelse continue;
            if (self.window == m.hwnd) {
                self.fromQueue(m);
                break;
            }
        };
    }
    return W.CallNextHookEx(sys.none(W.HHOOK), code, wparam, lparam);
}

fn fromQueue(self: *Subclass, m: *W.MSG) void {
    // Uninstalling, so it only forwards
    if (@atomicLoad(usize, slot(self.stub, .handler), .seq_cst) == 0) return;
    const message: Message = .{ .window = self.window, .msg = m.message, .wparam = @backingInt(m.wParam), .lparam = @backingInt(m.lParam) };
    if (self.handler.func(self.handler.ctx, &message) != null) {
        // Its loop won't translate it now, so make its chars here, which come back through the queue
        if (m.message == W.WM_KEYDOWN or m.message == W.WM_SYSKEYDOWN) _ = W.TranslateMessage(m);
        m.message = W.WM_NULL;
        self.queued.set = false;
        return;
    }
    self.queued = .{ .set = true, .msg = m.message, .wparam = @backingInt(m.wParam), .lparam = @backingInt(m.lParam), .time = m.time };
}

/// Restores the original proc if nobody subclassed after us, and frees once no handler is running. If one still is after the wait, returns false and leaks it, and whatever its handler uses must be leaked too.
pub fn uninstall(self: *Subclass) bool {
    // The stub only forwards from now on
    @atomicStore(usize, slot(self.stub, .handler), 0, .seq_cst);
    const unhooked = self.unhookQueue();

    if (procOf(self.window) == @as(isize, @bitCast(self.stub))) {
        _ = windows.setLong(self.window, .GWLP_WNDPROC, @bitCast(slot(self.stub, .original).*));
    } else {
        log.warn("window 0x{x} was subclassed after us, so its stub stays, only passing on", .{@backingInt(self.window)});
    }

    const active = slot(self.stub, .active);
    var waited: u32 = 0;
    while (@atomicLoad(usize, active, .seq_cst) != 0) : (waited += 1) {
        if (waited >= uninstall_timeout_ms) {
            log.err("window message handler is still running after {d} ms, so the subclass leaks", .{uninstall_timeout_ms});
            return false;
        }
        os.thread.sleepMs(1);
    }
    if (!unhooked) {
        log.err("window queue hook is still running after {d} ms, so the subclass leaks", .{uninstall_timeout_ms});
        return false;
    }
    self.allocator.destroy(self);
    return true;
}

/// Skips the handler.
pub fn callOriginal(self: *const Subclass, msg: u32, wparam: usize, lparam: isize) isize {
    const original = @atomicLoad(usize, slot(self.stub, .original), .seq_cst);
    return @backingInt(W.CallWindowProcW(@ptrFromInt(original), self.window, msg, windows.wparam(wparam), windows.lparam(lparam)));
}

/// Called from the stub. `result` gets the return value if eaten.
fn handle(hwnd: Handle, msg: u32, wparam: usize, lparam: isize, result: *isize, self: *Subclass) callconv(.winapi) bool {
    // The queue hook's had this one already
    if (isKey(msg) and self.queued.matches(msg, wparam, lparam)) {
        self.queued.set = false;
        return false;
    }
    const message: Message = .{ .window = hwnd, .msg = msg, .wparam = wparam, .lparam = lparam };
    const consumed = self.handler.func(self.handler.ctx, &message) orelse return false;
    result.* = consumed;
    return true;
}

fn slot(stub: usize, comptime s: stubs.Slot) *usize {
    const slots = @intFromPtr(stubs.template.slots) - @intFromPtr(stubs.template.start);
    return @ptrFromInt(stub + slots + @backingInt(s) * @sizeOf(usize));
}

fn stubSize() usize {
    return @intFromPtr(stubs.template.end) - @intFromPtr(stubs.template.start);
}

const tests = struct {
    const testing = std.testing;
    const MSG_CONSUMED = W.WM_USER + 1;
    const MSG_OTHER = W.WM_USER + 2;

    const Counter = struct {
        seen: u32 = 0,
        last_wparam: usize = 0,

        fn consume(ctx: *anyopaque, m: *const Message) ?isize {
            const self: *Counter = @ptrCast(@alignCast(ctx));
            self.seen += 1;
            self.last_wparam = m.wparam;
            return if (m.msg == MSG_CONSUMED) 42 else null;
        }
    };

    test "install and uninstall" {
        const hwnd = try windows.createHidden();
        defer windows.destroy(hwnd);
        const original = procOf(hwnd);

        var counter: Counter = .{};
        const subclass = try install(testing.allocator, hwnd, .{ .ctx = &counter, .func = Counter.consume });
        const stub: isize = @bitCast(subclass.stub);
        try testing.expectEqual(42, windows.send(hwnd, MSG_CONSUMED, 7, 0));
        try testing.expectEqual(7, counter.last_wparam);
        try testing.expectEqual(0, windows.send(hwnd, MSG_OTHER, 0, 0));
        try testing.expectEqual(2, counter.seen);
        try testing.expectEqual(0, subclass.callOriginal(MSG_CONSUMED, 0, 0)); // skips the handler
        try testing.expectEqual(2, counter.seen);

        try testing.expect(subclass.uninstall());
        const restored = procOf(hwnd);
        try testing.expect(restored != stub);
        // 32-bit user32 may report a system class's proc through another thunk
        if (@sizeOf(usize) == 8) try testing.expectEqual(original, restored);
        try testing.expectEqual(0, windows.send(hwnd, MSG_CONSUMED, 0, 0));
        try testing.expectEqual(2, counter.seen);
    }

    const Keys = struct {
        downs: u32 = 0,

        /// Eats Q, lets the rest through.
        fn see(ctx: *anyopaque, m: *const Message) ?isize {
            const self: *Keys = @ptrCast(@alignCast(ctx));
            if (m.msg != W.WM_KEYDOWN) return null;
            self.downs += 1;
            return if (m.wparam == 'Q') 0 else null;
        }
    };

    /// Takes the next `msg` for `hwnd` off the queue, like a game's loop.
    fn take(hwnd: Handle, msg: u32) W.MSG {
        var m: W.MSG = .{};
        _ = W.PeekMessageW(&m, hwnd, msg, msg, .{ .PM_REMOVE = true });
        return m;
    }

    test "keys the game's loop never dispatches, like XNA's" {
        const hwnd = try windows.createHidden();
        defer windows.destroy(hwnd);
        var keys: Keys = .{};
        const subclass = try install(testing.allocator, hwnd, .{ .ctx = &keys, .func = Keys.see });
        defer _ = subclass.uninstall();
        if (subclass.hook == null) return error.SkipZigTest;

        // Taken but not dispatched still counts
        _ = windows.post(hwnd, W.WM_KEYDOWN, 'W', 1);
        try testing.expectEqual(W.WM_KEYDOWN, take(hwnd, W.WM_KEYDOWN).message);
        try testing.expectEqual(1, keys.downs);

        // Eaten, so the game's loop gets nothing
        _ = windows.post(hwnd, W.WM_KEYDOWN, 'Q', 1);
        try testing.expectEqual(W.WM_NULL, take(hwnd, W.WM_KEYDOWN).message);
        try testing.expectEqual(2, keys.downs);

        // Dispatched after, it's not handed over twice
        _ = windows.post(hwnd, W.WM_KEYDOWN, 'E', 1);
        var m = take(hwnd, W.WM_KEYDOWN);
        _ = W.DispatchMessageW(&m);
        try testing.expectEqual(3, keys.downs);

        // Sent straight to the window, it never was on the queue
        _ = windows.send(hwnd, W.WM_KEYDOWN, 'E', 1);
        try testing.expectEqual(4, keys.downs);
    }

    var overlay_prev: isize = 0;

    fn overlayProc(hwnd: Handle, msg: u32, wparam: F.WPARAM, lparam: F.LPARAM) callconv(.winapi) F.LRESULT {
        return W.CallWindowProcW(@ptrFromInt(@as(usize, @bitCast(overlay_prev))), hwnd, msg, wparam, lparam);
    }

    test "uninstall under another subclass" {
        const saved = testing.log_level;
        testing.log_level = .err;
        defer testing.log_level = saved;

        const hwnd = try windows.createHidden();
        defer windows.destroy(hwnd);

        var counter: Counter = .{};
        const subclass = try install(testing.allocator, hwnd, .{ .ctx = &counter, .func = Counter.consume });
        // Someone subclasses on top of us
        overlay_prev = windows.setLong(hwnd, .GWLP_WNDPROC, @bitCast(@intFromPtr(&overlayProc)));
        try testing.expectEqual(42, windows.send(hwnd, MSG_CONSUMED, 0, 0));

        try testing.expect(subclass.uninstall());
        try testing.expectEqual(@as(isize, @bitCast(@intFromPtr(&overlayProc))), procOf(hwnd));
        // Them -> our pass-through stub -> original. Not eaten any more, but still works
        try testing.expectEqual(0, windows.send(hwnd, MSG_CONSUMED, 0, 0));
        try testing.expectEqual(1, counter.seen);
    }
};

test {
    _ = tests;
}
