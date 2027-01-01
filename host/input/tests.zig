//! Tests `Input` on a hidden window standing in for the game's.

const std = @import("std");
const os = @import("lib_os");
const hook = @import("host_hook");
const window = @import("lib_window");
const input = @import("root.zig");
const Input = @import("Input.zig");
const Focus = @import("Focus.zig");
const raw = @import("raw.zig");
const xinput = @import("xinput.zig");

const testing = std.testing;
const W = input.W;
const Ui = @import("wraith_ui").Wraith.Ui;
const sys = os.sys;
const F = sys.Win32.Foundation;
const M = sys.Win32.UI.WindowsAndMessaging;
const K = sys.Win32.UI.Input.KeyboardAndMouse;
const I = sys.Win32.UI.Input.Ime;
const Handle = window.Handle;
const Control = input.Control;
const Router = input.Router;
const cam: input.Owner = 1;

const Rig = struct {
    hwnd: Handle,
    input: *Input,
    events: std.ArrayList(Router.Event) = .empty,
    ours: ?Handle = null,

    also: ?Handle = null,

    tool: ?Handle = null,

    claims: ?input.Chord = null,

    fn init(self: *Rig) !void {
        try self.initWith(try window.createHidden());
    }

    /// `hwnd` is destroyed with it.
    fn initWith(self: *Rig, hwnd: Handle) !void {
        self.* = .{ .hwnd = hwnd, .input = undefined };
        errdefer window.destroy(self.hwnd);
        game.install(self.hwnd);
        errdefer game.uninstall(self.hwnd);
        self.input = try Input.create(testing.allocator, .{ .ctx = self, .event = event, .claim = claim, .isOurs = isOurs, .isTool = isTool }, .{ .pads = false });
        errdefer _ = self.input.destroy();
        try self.input.attach(self.hwnd);
    }

    fn deinit(self: *Rig) void {
        if (!self.input.destroy()) @panic("a call never left a hook");
        game.uninstall(self.hwnd);
        window.destroy(self.hwnd);
        self.events.deinit(testing.allocator);
        if (!hook.deinit()) @panic("a call never left a hook");
    }

    fn send(self: *Rig, msg: u32, wparam: usize, lparam: isize) isize {
        return window.send(self.hwnd, msg, wparam, lparam);
    }

    fn event(ctx: *anyopaque, e: *const Router.Event) void {
        const self: *Rig = @ptrCast(@alignCast(ctx));
        self.events.append(testing.allocator, e.*) catch {};
    }

    fn claim(ctx: *anyopaque, control: Control, mods: Ui.Mods, _: *const input.Origin) ?input.Router.Claimed {
        const self: *Rig = @ptrCast(@alignCast(ctx));
        const c = self.claims orelse return null;
        return if (c.control == control and c.mods == mods) .{ .owner = cam } else null;
    }

    /// `back` counts from the last event.
    fn said(self: *const Rig, back: usize) W.InputWhat.Value {
        return self.events.items[self.events.items.len - 1 - back].input.what.get().?;
    }

    fn isOurs(ctx: *anyopaque, w: Handle) bool {
        const self: *Rig = @ptrCast(@alignCast(ctx));
        return self.ours == w or self.also == w;
    }

    fn isTool(ctx: *anyopaque, w: Handle) bool {
        const self: *Rig = @ptrCast(@alignCast(ctx));
        return self.tool == w;
    }
};

fn handleOf(w: Handle) usize {
    return @bitCast(@backingInt(w));
}

const game = struct {
    var prev: isize = 0;
    var counts: [0x400]u32 = @splat(0);
    var last_wparams: [0x400]usize = @splat(0);
    var last_mouse: isize = 0;

    var raw_key: ?raw.KeyRecord = null;

    /// As SDL does when it loses the focus.
    var leaves_topmost = false;

    fn count(msg: u32) u32 {
        return counts[msg];
    }

    fn lastWparam(msg: u32) usize {
        return last_wparams[msg];
    }

    fn install(w: Handle) void {
        counts = @splat(0);
        last_wparams = @splat(0);
        raw_key = null;
        leaves_topmost = false;
        prev = window.setLong(w, .GWLP_WNDPROC, @bitCast(@intFromPtr(&proc)));
    }

    fn uninstall(w: Handle) void {
        _ = window.setLong(w, .GWLP_WNDPROC, prev);
    }

    fn proc(w: Handle, msg: u32, wparam: F.WPARAM, lparam: F.LPARAM) callconv(.winapi) F.LRESULT {
        if (msg < counts.len) {
            counts[msg] += 1;
            last_wparams[msg] = @backingInt(wparam);
            if (msg == M.WM_MOUSEMOVE) last_mouse = @backingInt(lparam);
        }
        if (msg == M.WM_INPUT) {
            var buf: [raw.max_size]u8 align(8) = undefined;
            if (raw.read(sys.Win32.UI.Input.GetRawInputData, @backingInt(lparam), &buf)) |record| raw_key = raw.keyOf(record, raw.native);
        }
        if (msg == M.WM_ACTIVATEAPP and @backingInt(wparam) == 0 and leaves_topmost) _ = M.SetWindowPos(w, M.HWND_NOTOPMOST, 0, 0, 0, 0, .{ .SWP_NOMOVE = true, .SWP_NOSIZE = true });
        // A game's own proc passes this to DefWindowProc, but a STATIC's doesn't
        if (msg == M.WM_ACTIVATE) return M.DefWindowProcW(w, msg, wparam, lparam);
        return M.CallWindowProcW(@ptrFromInt(@as(usize, @bitCast(prev))), w, msg, wparam, lparam);
    }
};

test "the game sees what it owns; a capture hides the rest and tells it what's up" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();

    _ = rig.send(M.WM_KEYDOWN, 'W', 0x0011_0001);
    try testing.expectEqual(1, game.count(M.WM_KEYDOWN));
    try testing.expect(rig.said(0) == .press);
    try testing.expectEqual(Router.game, rig.events.items[0].owner);

    rig.input.capture(.mouse, cam);
    window.pump();
    try testing.expectEqual(0, game.count(M.WM_KEYUP)); // the keyboard wasn't taken

    rig.input.capture(.keyboard, cam);
    _ = rig.send(M.WM_KEYDOWN, 'Q', 0x0010_0001);
    try testing.expectEqual(1, game.count(M.WM_KEYDOWN));
    try testing.expectEqual(cam, rig.events.getLast().owner);
    // Sent later, on the window thread
    try testing.expectEqual(0, game.count(M.WM_KEYUP));
    window.pump();
    try testing.expectEqual(1, game.count(M.WM_KEYUP));
    try testing.expectEqual('W', game.lastWparam(M.WM_KEYUP));

    rig.input.capture(.keyboard, Router.game);
    rig.input.capture(.keyboard, cam);
    window.pump();
    try testing.expectEqual(1, game.count(M.WM_KEYUP));
    // Text goes with the keyboard
    _ = rig.send(M.WM_CHAR, 'q', 0);
    try testing.expectEqual(0, game.count(M.WM_CHAR));
    try testing.expectEqual('q', rig.said(0).text);
}

test "Alt+F4 still closes while the keyboard's taken" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    rig.input.capture(.keyboard, cam);

    const alt: isize = 1 << 29;
    const vk_f4 = @backingInt(K.VIRTUAL_KEY.VK_F4);
    const f4_scan: isize = 0x003E_0001;
    _ = rig.send(M.WM_SYSKEYDOWN, vk_f4, alt | f4_scan | (1 << 30));
    _ = rig.send(M.WM_KEYDOWN, vk_f4, f4_scan);
    var msg: M.MSG = .{};
    try testing.expect(!sys.ok(M.PeekMessageW(&msg, rig.hwnd, M.WM_SYSCOMMAND, M.WM_SYSCOMMAND, .{ .PM_REMOVE = true })));

    _ = rig.send(M.WM_SYSKEYDOWN, vk_f4, alt | f4_scan);
    try testing.expectEqual(0, game.count(M.WM_SYSKEYDOWN));
    // Taken off the queue, or the window would really close
    try testing.expect(sys.ok(M.PeekMessageW(&msg, rig.hwnd, M.WM_SYSCOMMAND, M.WM_SYSCOMMAND, .{ .PM_REMOVE = true })));
    try testing.expectEqual(M.SC_CLOSE, @backingInt(msg.wParam));
}

const mk = struct {
    const LBUTTON = 0x01;
    const RBUTTON = 0x02;
    const SHIFT = 0x04;
    const XBUTTON1 = 0x20;
};

test "mouse messages lose what the game doesn't hold" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();

    _ = rig.send(M.WM_RBUTTONDOWN, mk.RBUTTON, 0x0014_000A);
    _ = rig.send(M.WM_KEYDOWN, 0x10, 0x002A_0001); // left Shift
    try testing.expectEqual(1, game.count(M.WM_RBUTTONDOWN));
    // The game never sees a claimed button. Shift is held, so it's in the chord
    rig.claims = .{ .control = .mouseButton(.left), .mods = .{ .shift = true } };
    _ = rig.send(M.WM_LBUTTONDOWN, mk.LBUTTON | mk.RBUTTON, 0x0014_000A);
    try testing.expectEqual(0, game.count(M.WM_LBUTTONDOWN));
    _ = rig.send(M.WM_MOUSEMOVE, mk.LBUTTON | mk.RBUTTON | mk.SHIFT | mk.XBUTTON1, 0x0015_000B);
    try testing.expectEqual(mk.RBUTTON | mk.SHIFT, game.lastWparam(M.WM_MOUSEMOVE));

    // With the keyboard taken, moves have no Shift. With the mouse taken, there are no moves
    rig.input.capture(.keyboard, cam);
    _ = rig.send(M.WM_MOUSEMOVE, mk.RBUTTON | mk.SHIFT, 0x0016_000C);
    try testing.expectEqual(mk.RBUTTON, game.lastWparam(M.WM_MOUSEMOVE));
    rig.input.capture(.mouse, cam);
    _ = rig.send(M.WM_MOUSEMOVE, 0, 0x0017_000D);
    _ = rig.send(M.WM_MOUSEWHEEL, 120 << 16, 0x0014_000A);
    try testing.expectEqual(2, game.count(M.WM_MOUSEMOVE));
    try testing.expectEqual(0, game.count(M.WM_MOUSEWHEEL));
    window.pump();
    try testing.expectEqual(1, game.count(M.WM_RBUTTONUP));
    try testing.expect(rig.said(1) == .cursor);
}

test "polls see only what the game owns" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    const VK_A = 0x41;
    const VK_B = 0x42;
    var state: [256]u8 = @splat(0);
    state[VK_A] = 0x80;
    state[VK_B] = 0x80;
    _ = K.SetKeyboardState(&state[0]);
    defer {
        var cleared: [256]u8 = @splat(0);
        _ = K.SetKeyboardState(&cleared[0]);
    }
    try testing.expect(K.GetKeyState(VK_A) < 0);

    // Claimed before its message comes, as a poll can be first
    rig.claims = .{ .control = .key(.a) };
    try testing.expectEqual(0, K.GetKeyState(VK_A));
    var seen: [256]u8 = undefined;
    _ = K.GetKeyboardState(&seen[0]);
    try testing.expectEqual(0, seen[VK_A] & 0x80);
    try testing.expectEqual(0x80, seen[VK_B] & 0x80);
    {
        input.bypass.begin();
        defer input.bypass.end();
        try testing.expect(K.GetKeyState(VK_A) < 0);
    }
    rig.claims = null;
    rig.input.capture(.keyboard, cam);
    try testing.expectEqual(0, K.GetKeyState(VK_B));
    rig.input.capture(.keyboard, Router.game);
    try testing.expect(K.GetKeyState(VK_B) < 0);
}

test "the cursor stands still for the game while it hasn't the mouse" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    var start: F.POINT = .{};
    _ = M.GetCursorPos(&start);
    rig.input.capture(.mouse, cam);
    defer rig.input.capture(.mouse, Router.game);

    var seen: F.POINT = .{};
    try testing.expect(sys.ok(M.GetCursorPos(&seen)));
    try testing.expectEqual(start, seen);
    // Swallowed, so the real one stays
    try testing.expect(sys.ok(M.SetCursorPos(start.x + 40, start.y + 40)));
    try testing.expectEqual(F.POINT{ .x = start.x + 40, .y = start.y + 40 }, blk: {
        _ = M.GetCursorPos(&seen);
        break :blk seen;
    });
    input.bypass.begin();
    defer input.bypass.end();
    var actual: F.POINT = .{};
    _ = M.GetCursorPos(&actual);
    try testing.expectEqual(start, actual);
}

test "a game that puts the cursor back while it hasn't the mouse is told it's there" {
    var rig: Rig = undefined;
    try rig.initWith(try window.createHiddenTopmost());
    defer rig.deinit();
    try testing.expect(sys.ok(M.SetWindowPos(rig.hwnd, M.HWND_TOPMOST, 50, 50, 200, 200, .{ .SWP_NOACTIVATE = true })));
    rig.input.capture(.mouse, cam);
    defer rig.input.capture(.mouse, Router.game);
    const middle = window.toScreen(rig.hwnd, .{ .x = 60, .y = 70 });
    const before = game.count(M.WM_MOUSEMOVE);
    for (0..2) |_| {
        try testing.expect(sys.ok(M.SetCursorPos(middle.x, middle.y)));
        window.pump();
    }
    try testing.expectEqual(before + 1, game.count(M.WM_MOUSEMOVE));
    try testing.expectEqual((70 << 16) | 60, game.last_mouse);
    try testing.expectEqual(0, rig.events.items.len);
}

test "a taken cursor is heard though the game drops its moves and makes its own" {
    var rig: Rig = undefined;
    try rig.initWith(try window.createHiddenTopmost());
    defer rig.deinit();
    var at: F.POINT = .{};
    _ = M.GetCursorPos(&at);
    rig.input.capture(.mouse, cam);
    defer rig.input.capture(.mouse, Router.game);
    _ = rig.send(M.WM_MOUSEMOVE, 0, (@as(isize, at.y & 0xFFFF) << 16) | @as(isize, at.x & 0xFFFF));
    try testing.expectEqual(0, rig.events.items.len);

    // Not under the cursor
    rig.input.settleCursor();
    try testing.expectEqual(0, rig.events.items.len);
    // A STATIC without SS_NOTIFY isn't found under the cursor
    _ = window.setLong(rig.hwnd, .GWL_STYLE, window.getLong(rig.hwnd, .GWL_STYLE) | 0x100);
    try testing.expect(sys.ok(M.SetWindowPos(rig.hwnd, M.HWND_TOPMOST, at.x - 60, at.y - 60, 200, 200, .{ .SWP_NOACTIVATE = true, .SWP_SHOWWINDOW = true })));
    rig.input.settleCursor();
    rig.input.settleCursor();
    try testing.expectEqual(1, rig.events.items.len);
    try testing.expectEqual(cam, rig.events.items[0].owner);
    const seen = rig.said(0).cursor;
    try testing.expectEqual(at.x, seen.screen.x);
    try testing.expectEqual(at.y, seen.screen.y);
}

fn cursorCount() i32 {
    input.bypass.begin();
    defer input.bypass.end();
    const n = M.ShowCursor(sys.of(true)) - 1;
    _ = M.ShowCursor(sys.of(false));
    return n;
}

test "the cursor shows for us whatever the game says, and is the game's again after, as its calls since have it" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    const before = cursorCount();
    rig.input.wantCursor(.shown);
    _ = rig.send(rig.input.task_msg, @backingInt(Input.Task.cursor), 0);
    try testing.expect(cursorCount() >= 0);
    // The game gets the count it expects
    try testing.expectEqual(before - 1, M.ShowCursor(sys.of(false)));
    try testing.expectEqual(before - 2, M.ShowCursor(sys.of(false)));
    try testing.expect(cursorCount() >= 0);
    rig.input.wantCursor(.hidden);
    _ = rig.send(rig.input.task_msg, @backingInt(Input.Task.cursor), 0);
    try testing.expect(cursorCount() < 0);
    rig.input.wantCursor(.game);
    _ = rig.send(rig.input.task_msg, @backingInt(Input.Task.cursor), 0);
    try testing.expectEqual(before - 2, cursorCount());
    try testing.expectEqual(before - 1, M.ShowCursor(sys.of(true)));
    try testing.expectEqual(before, M.ShowCursor(sys.of(true)));
}

test "a held cursor goes back where it was" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    input.bypass.begin();
    defer input.bypass.end();
    var start: F.POINT = .{};
    _ = M.GetCursorPos(&start);
    rig.input.holdCursor(true);
    rig.input.holdCursor(false);
    var after: F.POINT = .{};
    _ = M.GetCursorPos(&after);
    try testing.expectEqual(start, after);
}

test "how far a held cursor got is how the mouse moved, unless raw input's told of it" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    rig.input.capture(.mouse, cam);
    rig.input.movedFrom(.{ .x = 10, .y = 10 }, .{ .x = 13, .y = 8 });
    try testing.expectEqual(2, rig.events.items.len);
    try testing.expectEqual(cam, rig.events.items[0].owner);
    try testing.expectEqual(3, rig.said(1).axis.value);
    try testing.expectEqual(-2, rig.said(0).axis.value);
    rig.input.movedFrom(.{ .x = 10, .y = 10 }, .{ .x = 10, .y = 10 });
    try testing.expectEqual(2, rig.events.items.len);

    const l = raw.native;
    var buf: [raw.max_size]u8 align(8) = @splat(0);
    const record = buf[0..l.mouseSize()];
    std.mem.writeInt(u32, record[0..4], raw.mouse_kind, .little);
    std.mem.writeInt(u32, record[4..8], @intCast(record.len), .little);
    std.mem.writeInt(i32, record[l.header + 12 ..][0..4], 5, .little);
    _ = rig.input.routeRecord(.{ .source = .rawInput }, record, l);
    try testing.expectEqual(3, rig.events.items.len);
    try testing.expectEqual(5, rig.said(0).axis.value);
    rig.input.movedFrom(.{ .x = 10, .y = 10 }, .{ .x = 15, .y = 10 });
    try testing.expectEqual(3, rig.events.items.len);
}

test "the IME skips the game while the keyboard's taken" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    rig.input.capture(.keyboard, cam);
    _ = rig.send(M.WM_IME_SETCONTEXT, 1, 0);
    _ = rig.send(M.WM_IME_STARTCOMPOSITION, 0, 0);
    try testing.expectEqual(0, game.count(M.WM_IME_SETCONTEXT));
    try testing.expectEqual(0, game.count(M.WM_IME_STARTCOMPOSITION));
    rig.input.capture(.keyboard, Router.game);
    _ = rig.send(M.WM_IME_SETCONTEXT, 1, 0);
    try testing.expectEqual(1, game.count(M.WM_IME_SETCONTEXT));
}

test "raw input it heard held is released by a record it reads" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    const a = rig.input.attached.?;
    _ = rig.input.router.press(.{ .source = .rawInput }, .key(.w), true, false);
    const w = input.keyIndex(.w);
    a.raw_held.keys.set(w);
    a.raw_held.fields[w] = .{ .vk = 'W', .make = 0x11 };

    rig.input.capture(.keyboard, cam);
    window.pump();
    try testing.expectEqual(1, game.count(M.WM_INPUT));
    const got = game.raw_key orelse return error.TestExpectedRecord;
    try testing.expectEqual(.w, got.key);
    try testing.expect(got.up);
}

test "focus lost to ours is hidden" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    const ours = try window.createHidden();
    defer window.destroy(ours);
    const other = try window.createHidden();
    defer window.destroy(other);
    rig.ours = ours;

    _ = rig.send(M.WM_ACTIVATE, 0, @bitCast(handleOf(ours)));
    _ = rig.send(M.WM_KILLFOCUS, handleOf(ours), 0);
    try testing.expectEqual(0, game.count(M.WM_ACTIVATE));
    try testing.expectEqual(0, game.count(M.WM_KILLFOCUS));

    _ = rig.send(M.WM_ACTIVATE, 0, @bitCast(handleOf(other)));
    _ = rig.send(M.WM_KILLFOCUS, handleOf(other), 0);
    try testing.expectEqual(1, game.count(M.WM_ACTIVATE));
    try testing.expectEqual(1, game.count(M.WM_KILLFOCUS));

    const focus = rig.input.focus.?;
    rig.ours = other;
    // No window in front and the thread isn't ours, so the game is told
    try testing.expectEqual(1, rig.send(M.WM_NCACTIVATE, 0, 0));
    _ = rig.send(M.WM_ACTIVATEAPP, 0, 1);
    try testing.expectEqual(1, game.count(M.WM_NCACTIVATE));
    try testing.expect(!focus.game_active.load(.acquire));
    const activates = game.count(M.WM_ACTIVATE);
    const set_focuses = game.count(M.WM_SETFOCUS);
    focus.ourWindowActivated(other, true);
    window.pump();
    try testing.expectEqual(1, game.lastWparam(M.WM_ACTIVATEAPP));
    try testing.expect(focus.game_active.load(.acquire));
    // Everything Windows would send, as games check different messages
    try testing.expectEqual(activates + 1, game.count(M.WM_ACTIVATE));
    try testing.expectEqual(1, game.lastWparam(M.WM_ACTIVATE));
    try testing.expectEqual(set_focuses + 1, game.count(M.WM_SETFOCUS));
    // The mouse stays free until the game is active
    try testing.expect(!rig.input.router.gameHas(.mouse));
    _ = rig.send(M.WM_ACTIVATEAPP, 1, 0);
    try testing.expect(rig.input.router.gameHas(.mouse));
}

test "a raw click is routed only over the game: over ours it's hidden, elsewhere the game's alone, while it has the mouse" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    const ours = try window.createHidden();
    defer window.destroy(ours);
    rig.ours = ours;
    const l = raw.native;
    var buf: [raw.max_size]u8 align(8) = undefined;
    const record = buf[0..l.mouseSize()];
    const mouse = struct {
        fn set(r: []u8, layout: raw.Layout, flags: u16) void {
            @memset(r, 0);
            std.mem.writeInt(u32, r[0..4], raw.mouse_kind, .little);
            std.mem.writeInt(u32, r[4..8], @intCast(r.len), .little);
            std.mem.writeInt(u16, r[layout.header + 4 ..][0..2], flags, .little);
        }
    }.set;
    const left = Control.mouseButton(.left);

    // Over the game: a move presses nothing, a click's the game's
    Input.setUnderCursorForTests(rig.hwnd);
    defer Input.setUnderCursorForTests(null);
    mouse(record, l, 0);
    _ = rig.input.routeRecord(.{}, record, l);
    for (input.members(Ui.MouseButton)) |b| try testing.expect(!rig.input.router.isHeld(.mouseButton(b)));
    mouse(record, l, 0x0001);
    try testing.expectEqual(Input.Seen.all, rig.input.routeRecord(.{}, record, l));
    try testing.expect(rig.input.router.gameSees(left));
    try testing.expect(rig.input.router.isHeld(left));
    mouse(record, l, 0x0002);
    _ = rig.input.routeRecord(.{}, record, l);

    // Hidden over our window, and nobody's
    Input.setUnderCursorForTests(ours);
    mouse(record, l, 0x0001);
    const seen = rig.input.routeRecord(.{}, record, l);
    try testing.expectEqual(1, seen.some.buttons);
    try testing.expect(!rig.input.router.isHeld(left));
    mouse(record, l, 0x0002);
    _ = rig.input.routeRecord(.{}, record, l);

    // Clicks on other programs reach the game, as without us
    const other = try window.createHidden();
    defer window.destroy(other);
    Input.setUnderCursorForTests(other);
    mouse(record, l, 0x0001);
    try testing.expectEqual(Input.Seen.all, rig.input.routeRecord(.{}, record, l));
    try testing.expect(!rig.input.router.isHeld(left));
    mouse(record, l, 0x0002);
    _ = rig.input.routeRecord(.{}, record, l);

    // Our window has the focus, so clicks outside it are hidden
    rig.input.setOursFocused(true);
    defer rig.input.setOursFocused(false);
    mouse(record, l, 0x0001);
    try testing.expectEqual(Input.Seen.none, rig.input.routeRecord(.{}, record, l));
    try testing.expect(!rig.input.router.isHeld(left));
}

test "raw input's keys typed in ours are theirs, but a key the game held still lets go" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    const l = raw.native;
    var buf: [raw.max_size]u8 align(8) = undefined;
    const record = buf[0..l.keyboardSize()];
    const key = struct {
        fn set(r: []u8, layout: raw.Layout, vk: u16, up: bool) void {
            @memset(r, 0);
            std.mem.writeInt(u32, r[0..4], raw.keyboard_kind, .little);
            std.mem.writeInt(u32, r[4..8], @intCast(r.len), .little);
            std.mem.writeInt(u16, r[layout.header..][0..2], @intCast(K.MapVirtualKeyW(vk, .MAPVK_VK_TO_VSC)), .little);
            std.mem.writeInt(u16, r[layout.header + 2 ..][0..2], if (up) 1 else 0, .little);
            std.mem.writeInt(u16, r[layout.header + 6 ..][0..2], vk, .little);
        }
    }.set;
    const a = Control.key(.a);
    const b = Control.key(.b);
    key(record, l, 'A', false);
    _ = rig.input.routeRecord(.{ .source = .rawInput }, record, l);
    try testing.expect(rig.input.router.ownerOf(a) == Router.game);
    rig.input.setOursFocused(true);
    defer rig.input.setOursFocused(false);
    key(record, l, 'B', false);
    try testing.expectEqual(Input.Seen.none, rig.input.routeRecord(.{ .source = .rawInput }, record, l));
    try testing.expect(!rig.input.router.isHeld(b) and !rig.input.router.gameSees(b));
    key(record, l, 'A', true);
    _ = rig.input.routeRecord(.{ .source = .rawInput }, record, l);
    try testing.expect(!rig.input.router.isHeld(a));
}

test "focus lost to ours, then by ours to another program, reaches the game" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    const ours = try window.createHidden();
    defer window.destroy(ours);
    rig.ours = ours;
    const focus = rig.input.focus.?;

    // From the game to our window: all hidden
    _ = rig.send(M.WM_ACTIVATE, 0, @bitCast(handleOf(ours)));
    _ = rig.send(M.WM_ACTIVATEAPP, 0, @intCast(os.thread.currentId()));
    _ = rig.send(M.WM_KILLFOCUS, handleOf(ours), 0);
    try testing.expectEqual(0, game.count(M.WM_ACTIVATE));
    try testing.expectEqual(0, game.count(M.WM_ACTIVATEAPP));
    try testing.expectEqual(0, game.count(M.WM_KILLFOCUS));
    try testing.expect(focus.game_active.load(.acquire));

    // Moving from our window to the game, or to another of ours, isn't passed on
    focus.ourWindowsDeactivated(os.thread.currentId());
    window.pump();
    try testing.expectEqual(0, game.count(M.WM_ACTIVATEAPP));

    // Our window to another program: the game is told what it missed
    focus.ourWindowsDeactivated(0);
    window.pump();
    try testing.expectEqual(1, game.count(M.WM_ACTIVATE));
    try testing.expectEqual(1, game.count(M.WM_ACTIVATEAPP));
    try testing.expectEqual(0, game.lastWparam(M.WM_ACTIVATEAPP));
    try testing.expectEqual(1, game.count(M.WM_KILLFOCUS));
    try testing.expect(!focus.game_active.load(.acquire));

    // Already inactive
    focus.ourWindowsDeactivated(0);
    window.pump();
    try testing.expectEqual(1, game.count(M.WM_ACTIVATEAPP));

    // Our window wakes the game, then another program takes over. The loss takes the wake back
    focus.ourWindowActivated(ours, true);
    window.pump();
    try testing.expect(focus.game_active.load(.acquire));
    const activates = game.count(M.WM_ACTIVATE);
    const kills = game.count(M.WM_KILLFOCUS);
    focus.ourWindowsDeactivated(0);
    window.pump();
    try testing.expect(!focus.game_active.load(.acquire));
    try testing.expectEqual(activates + 1, game.count(M.WM_ACTIVATE));
    try testing.expectEqual(0, game.lastWparam(M.WM_ACTIVATE));
    try testing.expectEqual(0, game.lastWparam(M.WM_NCACTIVATE));
    try testing.expectEqual(kills + 1, game.count(M.WM_KILLFOCUS));
}

test "a loss to ours on another thread, which names no window, reaches the game once ours loses to another program" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    const ours = try window.createHidden();
    defer window.destroy(ours);
    rig.ours = ours;
    defer Focus.setForegroundForTests(null);
    const lost = [_]u32{ M.WM_NCACTIVATE, M.WM_ACTIVATE, M.WM_ACTIVATEAPP, M.WM_KILLFOCUS };

    // Nothing's in front yet as Windows starts, or ours already is
    for ([_]?window.Handle{ null, ours }) |front| {
        Focus.setForegroundForTests(front);
        var before: [lost.len]usize = undefined;
        for (lost, &before) |msg, *n| n.* = game.count(msg);
        _ = rig.send(M.WM_NCACTIVATE, 0, 0);
        _ = rig.send(M.WM_ACTIVATE, 0, 0);
        Focus.setForegroundForTests(ours);
        _ = rig.send(M.WM_ACTIVATEAPP, 0, @intCast(os.thread.currentId()));
        _ = rig.send(M.WM_KILLFOCUS, 0, 0);
        for (lost, before) |msg, n| try testing.expectEqual(n, game.count(msg));

        Focus.setForegroundForTests(null);
        rig.input.focus.?.ourWindowsDeactivated(0);
        window.pump();
        for (lost, before) |msg, n| {
            try testing.expectEqual(n + 1, game.count(msg));
            if (msg != M.WM_KILLFOCUS) try testing.expectEqual(0, game.lastWparam(msg));
        }
        _ = rig.send(M.WM_NCACTIVATE, 1, 0);
        _ = rig.send(M.WM_ACTIVATE, 1, 0);
        _ = rig.send(M.WM_ACTIVATEAPP, 1, 0);
    }
}

test "the game captures the mouse only while it's active itself, or a click wouldn't activate it" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    const ours = try window.createClear();
    defer window.destroy(ours);
    rig.ours = ours;
    defer Focus.setForegroundForTests(null);
    defer _ = K.ReleaseCapture();

    // Another program to ours, which tells the game it's active
    _ = rig.send(M.WM_ACTIVATEAPP, 0, 1234);
    rig.input.focus.?.ourWindowActivated(ours, true);
    window.pump();
    try testing.expect(rig.input.focus.?.game_active.load(.acquire));
    _ = K.SetCapture(rig.hwnd);
    try testing.expect(sys.isNull(K.GetCapture()));
    // Ours still can
    _ = K.SetCapture(ours);
    try testing.expect(K.GetCapture() == ours);
    _ = K.ReleaseCapture();

    Focus.setForegroundForTests(rig.hwnd);
    _ = rig.send(M.WM_ACTIVATEAPP, 1, 0);
    _ = K.SetCapture(rig.hwnd);
    try testing.expect(K.GetCapture() == rig.hwnd);
}

const stay: M.SET_WINDOW_POS_FLAGS = .{ .SWP_NOMOVE = true, .SWP_NOSIZE = true, .SWP_NOACTIVATE = true };

test "ours with the focus is kept in front of a topmost game, and goes back once it hasn't it" {
    var rig: Rig = undefined;
    try rig.initWith(try window.createHiddenTopmost());
    defer rig.deinit();
    const ours = try window.createClear();
    defer window.destroy(ours);
    rig.ours = ours;
    // One on the game's thread would count as the game
    const thread = try window.Thread.start(testing.allocator, .{});
    defer thread.stop();
    const program = try window.Window.create(testing.allocator, thread, .{}, .{ .ctx = &rig, .func = unheard });
    defer program.destroy();
    const other = program.handle;
    const focus = rig.input.focus.?;
    defer Focus.setForegroundForTests(null);
    try testing.expect(window.isTopmost(rig.hwnd));

    Focus.setForegroundForTests(ours);
    focus.tick();
    window.pump();
    try testing.expect(window.isTopmost(ours));
    try testing.expect(window.isAbove(ours, rig.hwnd));
    // Another of our windows losing activation to this one leaves it in front
    focus.ourWindowsDeactivated(os.thread.currentId());
    window.pump();
    try testing.expect(window.isTopmost(ours));
    // The game raises itself, and its window's move ticks
    _ = M.SetWindowPos(rig.hwnd, M.HWND_TOPMOST, 0, 0, 0, 0, stay);
    window.pump();
    try testing.expect(window.isAbove(ours, rig.hwnd));
    // No window in front, like while Windows switches, changes nothing
    Focus.setForegroundForTests(null);
    focus.tick();
    window.pump();
    try testing.expect(window.isTopmost(ours));
    // Another program is in front, so ours isn't topmost
    Focus.setForegroundForTests(other);
    focus.tick();
    window.pump();
    try testing.expect(!window.isTopmost(ours));
}

test "the overlay's window stays in front of a game that's clicked, and is again after another program, where a tool's goes behind" {
    for ([_]bool{ false, true }) |is_topmost| {
        var rig: Rig = undefined;
        try rig.initWith(if (is_topmost) try window.createHiddenTopmost() else try window.createHidden());
        defer rig.deinit();
        const overlay = try window.createClear();
        defer window.destroy(overlay);
        const tool = try window.createClear();
        defer window.destroy(tool);
        rig.ours = overlay;
        rig.also = tool;
        rig.tool = tool;
        const thread = try window.Thread.start(testing.allocator, .{});
        defer thread.stop();
        const program = try window.Window.create(testing.allocator, thread, .{}, .{ .ctx = &rig, .func = unheard });
        defer program.destroy();
        const focus = rig.input.focus.?;
        defer Focus.setForegroundForTests(null);
        for ([_]Handle{ overlay, tool }) |w| {
            Focus.setForegroundForTests(w);
            focus.tick();
            window.pump();
        }
        try testing.expect(window.isAbove(tool, overlay) and window.isAbove(overlay, rig.hwnd));

        for (0..2) |_| {
            // Windows raises the game as it's clicked
            Focus.setForegroundForTests(rig.hwnd);
            _ = M.SetWindowPos(rig.hwnd, if (is_topmost) M.HWND_TOPMOST else M.HWND_TOP, 0, 0, 0, 0, stay);
            focus.tick();
            window.pump();
            try testing.expect(window.isAbove(overlay, rig.hwnd));
            try testing.expect(!window.isAbove(tool, rig.hwnd));

            Focus.setForegroundForTests(program.handle);
            _ = M.SetWindowPos(program.handle, M.HWND_TOP, 0, 0, 0, 0, stay);
            focus.tick();
            window.pump();
            try testing.expect(!window.isTopmost(overlay));
            try testing.expect(window.isAbove(program.handle, overlay));
        }

        // The focus goes to the game, not the overlay over it
        Focus.setForegroundForTests(rig.hwnd);
        focus.tick();
        Focus.setForegroundForTests(tool);
        focus.tick();
        window.pump();
        try testing.expect(window.isAbove(tool, overlay) and window.isAbove(overlay, rig.hwnd));
        focus.ourWindowClosing(tool, null);
        try testing.expectEqual(rig.hwnd, Focus.foreground());
    }
}

test "the overlay's window that's next as another program's closes leaves the focus to the game, if that had it" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    const ours = try window.createClear();
    defer window.destroy(ours);
    rig.ours = ours;
    const thread = try window.Thread.start(testing.allocator, .{});
    defer thread.stop();
    const program = try window.Window.create(testing.allocator, thread, .{}, .{ .ctx = &rig, .func = unheard });
    defer program.destroy();
    const focus = rig.input.focus.?;
    defer Focus.setForegroundForTests(null);
    for ([_]Handle{ rig.hwnd, ours }) |had| {
        for ([_]Handle{ had, program.handle, ours }) |w| {
            Focus.setForegroundForTests(w);
            focus.tick();
        }
        focus.ourWindowActivated(ours, false);
        try testing.expectEqual(had, Focus.foreground());
    }
    for ([_]Handle{ rig.hwnd, program.handle, ours }) |w| {
        Focus.setForegroundForTests(w);
        focus.tick();
    }
    focus.ourWindowActivated(ours, true);
    try testing.expectEqual(ours, Focus.foreground());
}

test "ours with the focus again goes above the program that had it, not just above the game" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    const ours = try window.createClear();
    defer window.destroy(ours);
    const other = try window.createClear();
    defer window.destroy(other);
    rig.ours = ours;
    // `other` counts as the game, so only a tool's window goes behind it
    rig.tool = ours;
    const focus = rig.input.focus.?;
    defer Focus.setForegroundForTests(null);
    for (0..2) |_| {
        Focus.setForegroundForTests(ours);
        focus.tick();
        window.pump();
        try testing.expect(window.isAbove(ours, other));
        _ = M.SetWindowPos(other, M.HWND_TOP, 0, 0, 0, 0, stay);
        Focus.setForegroundForTests(other);
        focus.tick();
        window.pump();
        try testing.expect(window.isAbove(other, ours));
    }
}

test "a topmost game that loses to another program goes behind it and ours, which stay in order" {
    var rig: Rig = undefined;
    try rig.initWith(try window.createHiddenTopmost());
    defer rig.deinit();
    const first = try window.createClear();
    defer window.destroy(first);
    const second = try window.createClear();
    defer window.destroy(second);
    rig.ours = first;
    rig.also = second;
    // One on the game's thread would count as the game
    const thread = try window.Thread.start(testing.allocator, .{});
    defer thread.stop();
    const program = try window.Window.create(testing.allocator, thread, .{}, .{ .ctx = &rig, .func = unheard });
    defer program.destroy();
    const focus = rig.input.focus.?;
    defer Focus.setForegroundForTests(null);
    game.leaves_topmost = true;
    for ([_]Handle{ first, second }) |w| {
        Focus.setForegroundForTests(w);
        focus.tick();
        window.pump();
    }
    try testing.expect(window.isAbove(second, first) and window.isAbove(first, rig.hwnd));

    Focus.setForegroundForTests(program.handle);
    _ = rig.send(M.WM_ACTIVATEAPP, 0, @intCast(window.threadOf(program.handle)));
    window.pump();
    try testing.expect(!focus.game_active.load(.acquire));
    try testing.expect(!window.isTopmost(rig.hwnd));
    try testing.expect(window.isAbove(program.handle, second));
    try testing.expect(window.isAbove(second, first));
    try testing.expect(window.isAbove(first, rig.hwnd));
}

fn unheard(_: *anyopaque, _: *window.Window, _: *const window.Message) ?isize {
    return null;
}

test "ours shown without activating goes in front of a topmost game, and back once another program has activation" {
    var rig: Rig = undefined;
    try rig.initWith(try window.createHiddenTopmost());
    defer rig.deinit();
    const ours = try window.createClear();
    defer window.destroy(ours);
    rig.ours = ours;
    const focus = rig.input.focus.?;
    try testing.expect(!window.isAbove(ours, rig.hwnd));

    focus.ourWindowShown(ours);
    window.pump();
    try testing.expect(window.isAbove(ours, rig.hwnd));
    try testing.expect(rig.input.router.gameHas(.mouse));
    _ = rig.send(M.WM_ACTIVATEAPP, 0, 1234);
    window.pump();
    try testing.expect(!window.isTopmost(ours));
}

test "what's held is let go as the game loses to another program, so the next press counts" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    const click: Control = .mouseButton(.left);
    // Pressed before Windows switched, released in the clicked program
    _ = rig.input.router.press(.{ .source = .rawInput }, click, true, false);
    _ = rig.send(M.WM_ACTIVATEAPP, 0, 1234);
    try testing.expect(!rig.input.router.isHeld(click));
}

test "a held button that's up by now is let go, as its release went where nothing heard it" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    const click: Control = .mouseButton(.left);
    // No button's down while tests run
    _ = rig.input.router.press(.{}, click, true, false);
    rig.input.settleButtons();
    try testing.expect(!rig.input.router.isHeld(click));
}

test "ours closing with the foreground hands it to the window it's over or the game, not whatever Windows would" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    const ours = try window.createClear();
    defer window.destroy(ours);
    const other = try window.createClear();
    defer window.destroy(other);
    rig.ours = ours;
    const focus = rig.input.focus.?;
    defer Focus.setForegroundForTests(null);

    Focus.setForegroundForTests(other);
    focus.ourWindowClosing(ours, null);
    try testing.expectEqual(other, Focus.foreground());
    Focus.setForegroundForTests(ours);
    focus.ourWindowClosing(ours, null);
    try testing.expectEqual(rig.hwnd, Focus.foreground());

    // Its tool's main window, only while that's visible
    _ = M.ShowWindow(other, .SW_HIDE);
    Focus.setForegroundForTests(ours);
    focus.ourWindowClosing(ours, other);
    try testing.expectEqual(rig.hwnd, Focus.foreground());
    _ = M.ShowWindow(other, .SW_SHOWNOACTIVATE);
    Focus.setForegroundForTests(ours);
    focus.ourWindowClosing(ours, other);
    try testing.expectEqual(other, Focus.foreground());

    _ = window.setLong(ours, .GWLP_HWNDPARENT, @backingInt(other));
    Focus.setForegroundForTests(ours);
    focus.ourWindowClosing(ours, null);
    try testing.expectEqual(other, Focus.foreground());
}

test "ours handing activation to another of ours on its own thread keeps it, with nothing in front yet" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    const ours = try window.createClear();
    defer window.destroy(ours);
    rig.ours = ours;
    const Other = struct {
        hwnd: ?Handle = null,
        made: os.sync.Signal = .{},
        done: os.sync.Signal = .{},

        fn run(o: *@This()) void {
            o.hwnd = window.createHidden() catch null;
            o.made.set();
            _ = o.done.wait(null);
            if (o.hwnd) |h| window.destroy(h);
        }
    };
    var other: Other = .{};
    const thread = try os.thread.spawn("test", &other, Other.run);
    defer {
        other.done.set();
        thread.join();
    }
    _ = other.made.wait(null);
    rig.also = other.hwnd orelse return error.CreateWindowFailed;
    const focus = rig.input.focus.?;

    focus.ourWindowActivated(ours, true);
    window.pump();
    try testing.expect(!rig.input.router.gameHas(.mouse));
    focus.ourWindowsDeactivated(window.threadOf(rig.also.?));
    window.pump();
    try testing.expect(!rig.input.router.gameHas(.mouse));
    try testing.expectEqual(0, game.count(M.WM_ACTIVATEAPP));
}

test "the IME's held on for our text, and the game's choice waits" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    const ime = rig.input.ime.?;
    const context = struct {
        fn of(hwnd: Handle) ?I.HIMC {
            const himc = sys.opt(I.ImmGetContext(hwnd)) orelse return null;
            _ = I.ImmReleaseContext(hwnd, himc);
            return himc;
        }
    }.of;
    _ = context(rig.hwnd) orelse return error.SkipZigTest; // no IMM here

    _ = I.ImmAssociateContext(rig.hwnd, sys.none(I.HIMC));
    try testing.expectEqual(null, context(rig.hwnd));
    ime.setTyping(true);
    ime.place(.{ .at = .{ .x = 10, .y = 20 }, .line_height = 16 });
    window.pump();
    try testing.expect(context(rig.hwnd) != null);
    // It keeps trying, and thinks it worked
    try testing.expect(sys.isNull(I.ImmAssociateContext(rig.hwnd, sys.none(I.HIMC))));
    try testing.expect(context(rig.hwnd) != null);
    ime.setTyping(false);
    window.pump();
    try testing.expectEqual(null, context(rig.hwnd));
}

test "what's sent goes only to a game in front, and is let go of once by the last holding it, or as the game isn't" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    defer Focus.setForegroundForTests(null);
    const s = &rig.input.sender;
    const sent = &s.sent_for_tests;
    const left: Control = .key(.left);

    try testing.expectError(error.NotInFront, s.press(left));
    Focus.setForegroundForTests(rig.hwnd);
    try testing.expectError(error.Invalid, s.press(.padButton(0, .a)));
    try testing.expectEqual(0, sent.items.len);

    try s.press(left);
    try s.press(left);
    s.release(left);
    try testing.expectEqual(1, sent.items.len);
    const down = sent.items[0].Anonymous.ki;
    try testing.expectEqual(K.VIRTUAL_KEY.VK_LEFT, down.wVk);
    try testing.expectEqual(0x4B, down.wScan);
    try testing.expect(down.dwFlags.KEYEVENTF_EXTENDEDKEY and !down.dwFlags.KEYEVENTF_KEYUP);
    s.release(left);
    try testing.expectEqual(2, sent.items.len);
    try testing.expect(sent.items[1].Anonymous.ki.dwFlags.KEYEVENTF_KEYUP);

    // Another program has the focus, so release it now, and once
    try s.press(.mouseButton(.x2));
    s.settle();
    try testing.expectEqual(3, sent.items.len);
    Focus.setForegroundForTests(null);
    s.settle();
    s.release(.mouseButton(.x2));
    try testing.expectEqual(4, sent.items.len);
    try testing.expect(sent.items[3].Anonymous.mi.dwFlags.MOUSEEVENTF_XUP and sent.items[3].Anonymous.mi.mouseData == 2);

    Focus.setForegroundForTests(rig.hwnd);
    try s.turn(.wheelY, -1.5);
    try testing.expectEqual(-180, @as(i32, @bitCast(sent.items[4].Anonymous.mi.mouseData)));
    rig.input.capture(.mouse, cam);
    try testing.expectError(error.NotInFront, s.turn(.moveX, 5));
    try s.press(left);
    s.release(left);
}

const Motors = struct { left: u16 = 0, right: u16 = 0 };
var motors: Motors = .{};

fn setMotors(_: u32, v: *input.Sender.Vibration) callconv(.winapi) u32 {
    motors = .{ .left = v.wLeftMotorSpeed, .right = v.wRightMotorSpeed };
    return xinput.success;
}

test "the game's motors run as it sets them, but while ours count" {
    var s: input.Sender = .{};
    var v: input.Sender.Vibration = .{ .wLeftMotorSpeed = 5 };
    try testing.expectEqual(xinput.success, s.gameSets(&setMotors, 1, &v));
    try testing.expectEqual(5, motors.left);
    s.ours[1] = .{ .wRightMotorSpeed = input.Sender.speed(1) };
    v.wLeftMotorSpeed = 7;
    _ = s.gameSets(&setMotors, 1, &v);
    try testing.expectEqual(Motors{ .right = 65535 }, motors);
    try testing.expectEqual(7, s.game[1].wLeftMotorSpeed);
    s.is_still = true;
    _ = s.gameSets(&setMotors, 1, &v);
    try testing.expectEqual(Motors{}, motors);
    try testing.expectEqual(7, s.game[1].wLeftMotorSpeed);
}

/// `xinput9_1_0`'s function calls `xinput1_4`'s.
var forwards_to: *input.Sender = undefined;

fn forwardMotors(user: u32, v: *input.Sender.Vibration) callconv(.winapi) u32 {
    return forwards_to.gameSets(&setMotors, user, v);
}

test "motors set through one hooked DLL that calls another don't wait for themselves" {
    var s: input.Sender = .{};
    forwards_to = &s;
    var v: input.Sender.Vibration = .{ .wLeftMotorSpeed = 5 };
    s.ours[1] = .{ .wRightMotorSpeed = 9 };
    try testing.expectEqual(xinput.success, s.gameSets(&forwardMotors, 1, &v));
    try testing.expectEqual(Motors{ .right = 9 }, motors);
    try testing.expectEqual(5, s.game[1].wLeftMotorSpeed);
}

test "XInput's hooked as it loads, and hides what the game doesn't own" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    const get = xinput.find() orelse return error.SkipZigTest;
    // Another thread hooks it just after it loads
    var waited: u32 = 0;
    while (!Input.PadState.covers(@intFromPtr(get)) and waited < 2000) : (waited += 1) os.thread.sleepMs(1);
    try testing.expect(Input.PadState.covers(@intFromPtr(get)));
    rig.input.capture(.pad, cam);
    var state: xinput.State = .{};
    // Without a pad, this only checks that the result is passed on
    if (get(0, &state) == xinput.success) try testing.expectEqual(xinput.Gamepad{}, state.Gamepad);
    const back: xinput.Keystroke = .{ .VirtualKey = .VK_PAD_BACK };
    try testing.expect(rig.input.hidesKeystroke(&back));
    rig.input.capture(.pad, Router.game);
    try testing.expect(!rig.input.hidesKeystroke(&back));
}
