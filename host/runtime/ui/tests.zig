const std = @import("std");
const os = @import("lib_os");
const math = @import("lib_math");
const usage = @import("lib_usage");
const native = @import("lib_window");
const gfx = @import("host_gfx");
const wraith = @import("wraith");
const Harness = @import("../Harness.zig");
const ToolThread = @import("ToolThread.zig");
const W = wraith.Wraith;

const testing = std.testing;
const sys = os.sys;
const M = sys.Win32.UI.WindowsAndMessaging;

fn handleOf(w: W.Window) native.Handle {
    return @fromBackingInt(@bitCast(w.handle()));
}

fn exists(w: native.Handle) bool {
    return sys.ok(M.IsWindow(w));
}

/// What an observer heard last.
const Heard = struct {
    events: [8]W.InputEvent = undefined,
    len: usize = 0,

    fn event(h: *Heard, e: W.InputEvent) void {
        h.events[h.len] = e;
        h.len += 1;
    }
};

const plain: W.WindowShape = .{ .rect = .{ .x = 100, .y = 200, .width = 300, .height = 100 }, .decorated = false, .taskbar = false, .noActivate = true };

test "a window's input goes to observers alone, on the screen too, and it goes with its plugin" {
    var h: Harness = undefined;
    try h.init(true);
    defer h.deinit();
    const p = &h.plugins[0];
    var heard: Heard = .{};
    _ = p.input().observe(.init(&heard, Heard.event));
    const w = p.windows().create(plain);
    const handle = handleOf(w);
    try testing.expect(gfx.our_windows.contains(handle));
    try testing.expectEqual(math.Rect{ .x = 100, .y = 200, .width = 300, .height = 100 }, w.rect());
    try testing.expectEqual(w.rect(), p.windows().clientRect(w.handle()));

    _ = native.send(handle, M.WM_MOUSEMOVE, 0, (20 << 16) | 10);
    _ = native.send(handle, M.WM_KEYDOWN, 'A', 0x1E << 16);
    h.present();
    try testing.expectEqual(2, heard.len);
    const moved = heard.events[0];
    try testing.expect(moved.ours);
    try testing.expectEqual(w.handle(), moved.window);
    try testing.expectEqual(math.Point{ .x = 10, .y = 20 }, moved.what.get().?.cursor.at);
    try testing.expectEqual(math.Point{ .x = 110, .y = 220 }, moved.what.get().?.cursor.screen);
    try testing.expectEqual(.a, heard.events[1].what.get().?.press.get().?.key);

    _ = native.send(handle, M.WM_CLOSE, 0, 0);
    try testing.expect(w.changes().close and exists(handle));
    try testing.expect(!w.changes().close);

    const second = p.windows().create(plain);
    const other = handleOf(second);
    second.drop();
    try testing.expect(!exists(other) and !gfx.our_windows.contains(other));

    p.tasks.cancel();
    p.things.close();
    try testing.expect(!exists(handle) and !gfx.our_windows.contains(handle));
    // Its holder still has it
    try testing.expectEqual(0, w.handle());
    w.show(true);
    w.drop();
    try testing.expect(p.windows().create(plain).table == null);
}

test "monitors have the primary first, and where the mouse is and Windows' theme can be read" {
    var h: Harness = undefined;
    try h.init(true);
    defer h.deinit();
    const w = h.plugins[0].windows();
    const monitors = w.monitors().slice();
    try testing.expect(monitors.len != 0 and monitors[0].primary);
    try testing.expect(monitors[0].dpiScale >= 1 and monitors[0].area.width >= monitors[0].work.width);
    _ = w.mouse();
    _ = w.lightApps();
    _ = w.underCursor();
    _ = w.focused();
}

test "the mouse is held for one at a time, till it's dropped or its plugin unloads" {
    var h: Harness = undefined;
    try h.init(true);
    defer h.deinit();
    const first = h.plugins[0].windows();
    const second = h.plugins[1].windows();
    const held = first.holdMouse();
    try testing.expect(held.table != null);
    try testing.expect(second.holdMouse().table == null);
    _ = held.moved();
    held.drop();
    const again = second.holdMouse();
    try testing.expect(again.table != null);
    h.plugins[1].unload();
    const last = first.holdMouse();
    try testing.expect(last.table != null);
    last.drop();
}

test "every plugin's windows that are shown are listed, and closed and minimized by their handles" {
    var h: Harness = undefined;
    try h.init(true);
    defer h.deinit();
    const windows = h.plugins[0].windows();
    const first = windows.create(plain);
    const second = h.plugins[1].windows().create(plain);
    const third = windows.create(plain);
    first.setTitle(.from("First"));
    second.setTitle(.from("Second"));
    for ([_]W.Window{ first, second, third }) |w| w.show(false);
    // The last has no title
    for ([_]W.Window{ first, second, third }) |w| try until(handleOf(w), {}, struct {
        fn f(x: native.Handle, _: void) bool {
            return native.isVisible(x);
        }
    }.f);
    const shown = windows.shown().slice();
    try testing.expectEqual(2, shown.len);
    try testing.expectEqualStrings("First", shown[0].title.slice());
    try testing.expectEqualStrings("Second", shown[1].title.slice());
    try testing.expectEqualStrings(h.plugins[1].things.id, shown[1].plugin.slice());
    try testing.expectEqual(second.handle(), shown[1].handle);
    try testing.expect(!shown[1].minimized);

    try testing.expect(windows.act(second.handle(), .minimize));
    try until(handleOf(second), {}, struct {
        fn f(x: native.Handle, _: void) bool {
            return sys.ok(M.IsIconic(x));
        }
    }.f);
    try testing.expect(windows.shown().slice()[1].minimized);
    const handle = first.handle();
    try testing.expect(windows.act(handle, .close));
    // It's posted, and sent messages would overtake it
    try until(first, {}, struct {
        fn f(x: W.Window, _: void) bool {
            return x.changes().close;
        }
    }.f);
    first.drop();
    try testing.expect(!windows.act(handle, .close));
    try testing.expectEqual(1, windows.shown().len);
}

/// A tool's content that records its calls as letters.
const Content = struct {
    buf: [64]u8 = undefined,
    len: usize = 0,
    lock: os.sync.Mutex = .{},
    frames: os.atomic.Value(u32) = .init(0),
    thread: u32 = 0,
    wrong_thread: bool = false,
    window: W.Window = .none,

    /// Set to make it create another window, stored in `more`.
    tool: *ToolThread = undefined,
    wants: os.atomic.Value(bool) = .init(false),
    more: W.Window = .none,

    /// Set to make it drop its tool from its own thread.
    leaves: os.atomic.Value(bool) = .init(false),

    /// Set to make it request the window list every frame.
    asks: os.atomic.Value(?*const W.Windows) = .init(null),

    fn add(c: *Content, letter: u8) void {
        c.lock.lock();
        defer c.lock.unlock();
        if (c.thread == 0) c.thread = os.thread.currentId();
        if (c.thread != os.thread.currentId()) c.wrong_thread = true;
        c.buf[c.len] = letter;
        c.len += 1;
    }

    pub fn attach(c: *Content, w: W.Window) void {
        c.window = w;
        c.add('a');
    }

    pub fn input(c: *Content, e: W.InputEvent) void {
        c.add(switch (e.what.get().?) {
            .press => 'p',
            .text => 't',
            else => return,
        });
    }

    pub fn frame(c: *Content) void {
        if (c.asks.load(.acquire)) |w| _ = w.monitors();
        if (c.wants.swap(false, .acq_rel)) c.more = c.tool.window(plain);
        if (c.leaves.swap(false, .acq_rel)) c.tool.drop();
    }

    pub fn show(c: *Content) void {
        _ = c.frames.fetchAdd(1, .release);
        os.thread.sleepMs(1);
    }

    pub fn detach(c: *Content) void {
        c.add('d');
        // Dropping it leaves it to the tool
        const still = c.window.handle() != 0;
        c.window.drop();
        if (!still) c.add('!');
    }

    pub fn drop(c: *Content) void {
        c.add('.');
    }

    fn got(c: *Content) []const u8 {
        c.lock.lock();
        defer c.lock.unlock();
        defer c.len = 0;
        return c.buf[0..c.len];
    }

    /// Waits for two more frames, so that one has started since.
    fn waitFrames(c: *Content) !void {
        const from = c.frames.load(.acquire);
        try until(c, from + 2, struct {
            fn f(x: *Content, n: u32) bool {
                return x.frames.load(.acquire) >= n;
            }
        }.f);
    }
};

fn until(ctx: anytype, arg: anytype, comptime f: fn (@TypeOf(ctx), @TypeOf(arg)) bool) !void {
    for (0..5000) |_| {
        if (f(ctx, arg)) return;
        os.thread.sleepMs(1);
    }
    return error.TestTimedOut;
}

const options: W.ToolOptions = .{ .key = .from("tools"), .title = .from("Example tools"), .size = .{ .width = 320, .height = 200 } };

test "a tool draws on its own thread, hears its input there, and goes with its plugin" {
    for ([_]bool{ true, false }) |on_fibers| {
        var h: Harness = undefined;
        try h.init(on_fibers);
        defer h.deinit();
        const p = &h.plugins[0];
        var heard: Heard = .{};
        _ = p.input().observe(.init(&heard, Heard.event));
        var c: Content = .{};
        c.tool = try ToolThread.create(&p.things, options, .of(&c));
        try c.waitFrames();
        try testing.expectEqualStrings("a", c.got());
        try testing.expect(c.thread != os.thread.currentId());
        const handle = handleOf(c.window);
        try testing.expect(native.isVisible(handle) and gfx.our_windows.contains(handle));
        var buf: [128]u8 = undefined;
        try testing.expectEqualStrings("Wraith.example.first.tools", native.appId(handle, &buf).?);

        _ = native.send(handle, M.WM_KEYDOWN, 'A', 0x1E << 16);
        _ = native.send(handle, M.WM_CHAR, 'a', 0);
        try c.waitFrames();
        try testing.expectEqualStrings("pt", c.got());
        h.present();
        try testing.expectEqual(0, heard.len);

        // Made there alone, and hidden, shown and gone with it
        try testing.expect(c.tool.window(plain).table == null);
        c.wants.store(true, .release);
        try c.waitFrames();
        const more = handleOf(c.more);
        try testing.expect(exists(more));
        c.more.show(false);
        try until(more, {}, struct {
            fn f(w: native.Handle, _: void) bool {
                return native.isVisible(w);
            }
        }.f);

        // Closing it hides it
        _ = native.send(handle, M.WM_CLOSE, 0, 0);
        try until(handle, more, struct {
            fn f(w: native.Handle, o: native.Handle) bool {
                return !native.isVisible(w) and !native.isVisible(o);
            }
        }.f);
        try testing.expect(!c.tool.isOpen());
        c.tool.setOpen(true);
        try until(handle, more, struct {
            fn f(w: native.Handle, o: native.Handle) bool {
                return native.isVisible(w) and native.isVisible(o);
            }
        }.f);

        p.unload();
        try testing.expectEqualStrings("d.", c.got());
        try testing.expect(!c.wrong_thread and !exists(handle) and !exists(more));
        const drawn = try usage.timing.find("example.first", .tool, "Example tools");
        try testing.expect(drawn.get().calls >= 2);
        // In its own frames, not the game's
        const in = drawn.nodes.load(.acquire).?.within.?;
        try testing.expectEqual(.frame, in.record.kind);
        try testing.expect(in != &usage.timing.game and in.tally.get().calls > 0);
        var late: Content = .{};
        try testing.expectError(error.Closing, ToolThread.create(&p.things, options, .of(&late)));
    }
}

test "a tool's frame that's given lists allocates nothing once it's had its first" {
    var h: Harness = undefined;
    try h.init(true);
    defer h.deinit();
    const p = &h.plugins[0];
    const windows = p.windows();
    var c: Content = .{ .asks = .init(&windows) };
    c.tool = try ToolThread.create(&p.things, options, .of(&c));
    for (0..5) |_| try c.waitFrames();
    const answers = try usage.heap.find("", "answers");
    const before = answers.allocs.load(.monotonic);
    try testing.expect(before > 0);
    for (0..10) |_| try c.waitFrames();
    try testing.expectEqual(before, answers.allocs.load(.monotonic));
    p.unload();
}

test "a tool's dropped from any thread, its own too" {
    var h: Harness = undefined;
    try h.init(true);
    defer h.deinit();
    const things = &h.plugins[0].things;
    var first: Content = .{};
    first.tool = try ToolThread.create(things, options, .of(&first));
    try first.waitFrames();
    first.tool.drop();
    try testing.expectEqualStrings("ad.", first.got());

    var second: Content = .{};
    second.tool = try ToolThread.create(things, options, .of(&second));
    try second.waitFrames();
    const handle = handleOf(second.window);
    second.leaves.store(true, .release);
    try until(handle, {}, struct {
        fn f(w: native.Handle, _: void) bool {
            return !exists(w);
        }
    }.f);
    try testing.expectEqualStrings("ad.", second.got());
}
