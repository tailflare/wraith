const std = @import("std");
const os = @import("lib_os");
const usage = @import("lib_usage");
const window = @import("lib_window");
const lib = @import("host_input");
const wraith = @import("wraith");
const Harness = @import("../Harness.zig");
const Input = @import("Input.zig");
const W = wraith.Wraith;
const Ui = @import("wraith_ui").Wraith.Ui;
const Skry = wraith.Skry;

const testing = std.testing;
const Control = lib.Control;
const sys = os.sys;
const F = sys.Win32.Foundation;
const M = sys.Win32.UI.WindowsAndMessaging;

/// What a plugin heard, as letters.
const Heard = struct {
    buf: [64]u8 = undefined,
    len: usize = 0,
    last: W.InputEvent = .{},
    drops: u32 = 0,

    fn add(h: *Heard, c: u8) void {
        h.buf[h.len] = c;
        h.len += 1;
    }

    fn event(h: *Heard, e: W.InputEvent) void {
        h.last = e;
        h.add(switch (e.what.get().?) {
            .press => 'p',
            .repeat => 'r',
            .release => if (e.synthetic) 's' else 'R',
            .axis => 'a',
            .text => 't',
            .cursor => 'c',
            .focusLost => 'f',
        });
    }

    fn held(h: *Heard, has: bool) void {
        h.add(if (has) 'g' else 'l');
    }

    fn dropped(h: *Heard) void {
        h.drops += 1;
    }

    /// Heard since the last call.
    fn got(h: *Heard) []const u8 {
        defer h.len = 0;
        return h.buf[0..h.len];
    }
};

fn press(h: *Harness, control: Control, down: bool) bool {
    return h.display.input.router().press(.{}, control, down, false);
}

fn push(p: *Harness.Plugin, mode: W.InputMode, told: *Heard, heard: *Heard) W.PushedMode {
    return p.input().pushMode(mode, .owned(told, Heard.held, Heard.dropped), .owned(heard, Heard.event, Heard.dropped));
}

const keyboard: W.InputMode = .{ .takes = .{ .keyboard = true } };

fn bind(c: W.InputContext, control: Control, mods: Ui.Mods, options: W.BindOptions, heard: *Heard) !W.Binding {
    return c.bind(.{ .control = control.api(), .mods = mods }, options, .owned(heard, Heard.event, Heard.dropped));
}

test "the newest mode counts, whole, and hears what it takes" {
    for ([_]bool{ true, false }) |on_fibers| {
        var h: Harness = undefined;
        try h.init(on_fibers);
        defer h.deinit();
        h.display.input.start();
        const cam = &h.plugins[0];
        const overlay = &h.plugins[1];
        var cam_heard: Heard = .{};
        var cam_told: Heard = .{};
        var ui_heard: Heard = .{};
        var ui_told: Heard = .{};

        try testing.expect(press(&h, .key(.w), true));
        const c = push(cam, keyboard, &cam_told, &cam_heard);
        try testing.expectEqualStrings("g", cam_told.got());
        try testing.expect(c.isActive() and !cam.input().gameHas(.keyboard));
        // The game had W, so it's hidden until released
        try testing.expect(!press(&h, .key(.w), false));
        try testing.expect(!press(&h, .key(.a), true));
        h.present();
        try testing.expectEqualStrings("p", cam_heard.got());

        const u = push(overlay, .{ .takes = .{ .keyboard = true }, .cursor = true }, &ui_told, &ui_heard);
        try testing.expectEqualStrings("l", cam_told.got());
        try testing.expectEqualStrings("g", ui_told.got());
        try testing.expect(u.isActive() and !c.isActive() and cam.input().mode().cursor);
        _ = press(&h, .key(.a), false);
        _ = press(&h, .key(.b), true);
        h.present();
        // A is taken from the camera while held, then B goes to the overlay
        try testing.expectEqualStrings("s", cam_heard.got());
        try testing.expectEqualStrings("p", ui_heard.got());
        _ = press(&h, .key(.b), false);

        // A newer mode taking only the mouse, so the game gets the keyboard
        var late: Heard = .{};
        const third = push(overlay, .{ .takes = .{ .mouse = true } }, &late, &late);
        try testing.expect(third.isActive() and overlay.input().gameHas(.keyboard) and !overlay.input().gameHas(.mouse));
        third.drop();
        try testing.expectEqualStrings("g", late.got());
        try testing.expectEqual(2, late.drops);
        try testing.expect(u.isActive() and !overlay.input().gameHas(.keyboard));
        try testing.expectEqualStrings("lg", ui_told.got());

        // Still active once changed
        u.set(keyboard);
        try testing.expect(u.isActive() and !cam.input().mode().cursor);

        u.drop();
        try testing.expectEqualStrings("g", cam_told.got());
        try testing.expectEqualStrings("", ui_told.got());
        try testing.expectEqual(1, ui_told.drops);
        cam.unload();
        try testing.expect(overlay.input().gameHas(.keyboard));
        try testing.expectEqualStrings("", cam_told.got());
        try testing.expectEqual(1, cam_heard.drops);
        try testing.expect(cam.input().pushMode(keyboard, .owned(&cam_told, Heard.held, Heard.dropped), .owned(&cam_heard, Heard.event, Heard.dropped)).table == null);
        try testing.expectEqual(2, cam_heard.drops);
        try testing.expect((try usage.timing.find("example.first", .input, "")).get().calls >= 2);
    }
}

test "bindings take their chord before modes, while their context's on" {
    var h: Harness = undefined;
    try h.init(true);
    defer h.deinit();
    h.display.input.start();
    const p = &h.plugins[0];
    const i = p.input();
    var bound: Heard = .{};
    var all: Heard = .{};
    var held: Heard = .{};
    var told: Heard = .{};
    _ = i.observe(.owned(&all, Heard.event, Heard.dropped));
    const context = i.context(false);
    const f8 = try bind(context, .key(.f8), .{ .ctrl = true }, .{}, &bound);
    try testing.expectError(error.Invalid, bind(context, .mouseAxis(.wheelY), .{}, .{}, &told));
    try testing.expectEqual(1, told.drops);
    _ = push(p, keyboard, &told, &held);

    _ = press(&h, .key(.leftCtrl), true);
    _ = press(&h, .key(.f8), true);
    _ = press(&h, .key(.f8), false);
    h.present();
    // The context is off, so the mode gets it
    try testing.expectEqualStrings("", bound.got());
    try testing.expectEqualStrings("ppR", held.got());
    try testing.expectEqualStrings("ppR", all.got());

    context.enable(true);
    try testing.expect(context.isEnabled());
    _ = press(&h, .key(.f8), true);
    _ = press(&h, .key(.f8), false);
    h.present();
    try testing.expectEqualStrings("pR", bound.got());
    try testing.expect(bound.last.to == .binding and bound.last.plugin.slice().len > 0);
    try testing.expectEqualStrings("", held.got());
    try testing.expectEqualStrings("pR", all.got());

    // Lasts this frame and the next
    i.pauseBindings();
    _ = press(&h, .key(.f8), true);
    _ = press(&h, .key(.f8), false);
    h.present();
    try testing.expectEqualStrings("", bound.got());
    try testing.expectEqualStrings("pR", held.got());
    h.present();

    // The newest context gets it, until it's gone
    const newer = i.context(false);
    newer.enable(true);
    var newest: Heard = .{};
    const lasting = try bind(newer, .key(.f8), .{ .ctrl = true }, .{}, &newest);
    _ = press(&h, .key(.f8), true);
    _ = press(&h, .key(.f8), false);
    newer.drop();
    h.present();
    try testing.expectEqualStrings("", newest.got());
    try testing.expectEqual(1, newest.drops);
    lasting.drop();
    _ = press(&h, .key(.f8), true);
    _ = press(&h, .key(.f8), false);
    h.present();
    try testing.expectEqualStrings("pR", bound.got());

    f8.drop();
    try testing.expectEqual(1, bound.drops);
    _ = held.got();
    _ = press(&h, .key(.f8), true);
    h.present();
    try testing.expectEqualStrings("", bound.got());
    try testing.expectEqualStrings("p", held.got());
    _ = all.got();
    p.unload();
    _ = press(&h, .key(.f8), false);
    h.present();
    try testing.expectEqualStrings("", all.got());
    try testing.expectEqual(1, all.drops);
}

const Once = struct {
    heard: Heard = .{},
    self: Skry.Owned = .none,

    fn event(o: *Once, e: W.InputEvent) void {
        o.heard.event(e);
        o.self.drop();
    }

    fn dropped(o: *Once) void {
        o.heard.dropped();
    }
};

test "an observer dropped from inside itself hears no more, and goes as it returns" {
    var h: Harness = undefined;
    try h.init(true);
    defer h.deinit();
    var once: Once = .{};
    once.self = h.plugins[0].input().observe(.owned(&once, Once.event, Once.dropped));
    _ = press(&h, .key(.a), true);
    _ = press(&h, .key(.a), false);
    h.present();
    h.present();
    try testing.expectEqualStrings("p", once.heard.got());
    try testing.expectEqual(1, once.heard.drops);
}

test "while a text box has the keyboard, only whileTyping bindings take keys, in the game or ours" {
    var h: Harness = undefined;
    try h.init(true);
    defer h.deinit();
    h.display.input.start();
    const i = h.plugins[0].input();
    var plain: Heard = .{};
    var typed: Heard = .{};
    const context = i.context(true);
    _ = try bind(context, .key(.i), .{}, .{}, &plain);
    _ = try bind(context, .key(.escape), .{}, .{ .whileTyping = true }, &typed);
    context.enable(true);
    const ours = try window.createHidden();
    defer window.destroy(ours);
    const keys = [_]Control{ .key(.i), .key(.escape) };

    i.setTyping(.typing);
    for (keys) |k| {
        _ = press(&h, k, true);
        _ = press(&h, k, false);
    }
    h.present();
    try testing.expectEqualStrings("", plain.got());
    try testing.expectEqualStrings("pR", typed.got());

    // An undo binding gets it unless the text box has something to undo
    var undoes: Heard = .{};
    _ = try bind(context, .key(.z), .{ .ctrl = true }, .{ .undoes = true }, &undoes);
    for ([_]W.TextBox{ .typing, .undoes }) |box| {
        i.setTyping(box);
        for ([_]Control{ .key(.leftCtrl), .key(.z) }) |k| _ = press(&h, k, true);
        for ([_]Control{ .key(.z), .key(.leftCtrl) }) |k| _ = press(&h, k, false);
    }
    h.present();
    try testing.expectEqualStrings("pR", undoes.got());
    i.setTyping(.none);

    // In our window, its own typing counts, not the game's
    const x = &h.display.input;
    x.setTypingIn(ours, .typing);
    for (keys) |k| for ([_]bool{ true, false }) |down| {
        _ = x.routeOurs(ours, .{ .press = .{ .control = k, .down = down } }, false);
    }
    _ = press(&h, .key(.i), true);
    _ = press(&h, .key(.i), false);
    h.present();
    try testing.expectEqualStrings("pR", plain.got());
    try testing.expectEqualStrings("pR", typed.got());
    x.removeWindow(ours, null);
    _ = x.routeOurs(ours, .{ .press = .{ .control = .key(.i), .down = true } }, false);
    h.present();
    try testing.expectEqualStrings("p", plain.got());
}

test "a binding that isn't for tools leaves them its key, and takes it anywhere else" {
    var h: Harness = undefined;
    try h.init(true);
    defer h.deinit();
    var heard: Heard = .{};
    const context = h.plugins[0].input().context(true);
    _ = try bind(context, .key(.end), .{}, .{ .inTools = false }, &heard);
    context.enable(true);
    const x = &h.display.input;
    for ([_]bool{ true, false }) |is_tool| {
        const ours = try window.createHidden();
        defer window.destroy(ours);
        try x.addWindow(ours, is_tool);
        defer x.removeWindow(ours, null);
        for ([_]bool{ true, false }) |down| _ = x.routeOurs(ours, .{ .press = .{ .control = .key(.end), .down = down } }, false);
        h.present();
        try testing.expectEqualStrings(if (is_tool) "" else "pR", heard.got());
    }
}

test "our windows' input goes to bindings first, the rest given back to the window or observed" {
    // Same with the game's input hooked or not
    for ([_]bool{ true, false }) |hooked| {
        var h: Harness = undefined;
        try h.init(true);
        defer h.deinit();
        if (hooked) h.display.input.start();
        const p = &h.plugins[0];
        const i = p.input();
        var bound: Heard = .{};
        var all: Heard = .{};
        var held: Heard = .{};
        var told: Heard = .{};
        _ = i.observe(.init(&all, Heard.event));
        _ = push(p, keyboard, &told, &held);
        const context = i.context(false);
        _ = try bind(context, .key(.f8), .{}, .{}, &bound);
        context.enable(true);
        const ours = try window.createHidden();
        defer window.destroy(ours);

        // Taken back for the window, and not queued
        const x = &h.display.input;
        const a = x.routeOurs(ours, .{ .press = .{ .control = .key(.a), .down = true } }, true).?;
        try testing.expect(a.ours and a.to == .window);
        try testing.expectEqual(@as(usize, @bitCast(@backingInt(ours))), a.window);
        try testing.expectEqual('a', x.routeOurs(ours, .{ .text = 'a' }, true).?.what.get().?.text);
        // A binding's press is queued and claimed, never given back
        try testing.expect(x.routeOurs(ours, .{ .press = .{ .control = .key(.f8), .down = true } }, true) == null);
        // Not taken back, so observers hear it
        _ = x.routeOurs(ours, .{ .press = .{ .control = .key(.a), .down = false } }, false);
        h.present();
        try testing.expectEqualStrings("p", bound.got());
        try testing.expectEqualStrings("pR", all.got());
        try testing.expectEqualStrings("", held.got());
    }
}

test "the newest word on how the game uses the mouse counts, till it's dropped or its plugin unloads" {
    var h: Harness = undefined;
    try h.init(true);
    defer h.deinit();
    const game = h.plugins[0].input();
    const other = h.plugins[1].input();
    try testing.expectEqual(.look, game.gameMouse());
    _ = game.setGameMouse(.point);
    try testing.expectEqual(.point, other.gameMouse());
    const no = other.setGameMouse(.look);
    try testing.expectEqual(.look, game.gameMouse());
    no.drop();
    try testing.expectEqual(.point, game.gameMouse());
    h.plugins[0].unload();
    try testing.expectEqual(.look, other.gameMouse());
}

test "the cursor and the held mouse are the newest mode's, till it's dropped or its plugin unloads" {
    var h: Harness = undefined;
    try h.init(true);
    defer h.deinit();
    const input = &h.display.input;
    var told: Heard = .{};
    try testing.expect(!h.plugins[1].input().mode().cursor);
    _ = push(&h.plugins[0], .{ .cursor = true }, &told, &told);
    const held = push(&h.plugins[1], .{ .holdMouse = true }, &told, &told);
    try testing.expect(input.hold.load(.acquire) and !input.cursor.load(.acquire));
    held.drop();
    try testing.expect(input.cursor.load(.acquire) and !input.hold.load(.acquire));
    h.plugins[0].unload();
    try testing.expect(!input.cursor.load(.acquire));
}

test "held bindings take their key whatever else is held, and passed through ones share it" {
    var h: Harness = undefined;
    try h.init(true);
    defer h.deinit();
    const p = &h.plugins[0];
    const i = p.input();
    var moved: Heard = .{};
    var faster: Heard = .{};
    var shared: Heard = .{};
    var held: Heard = .{};
    var told: Heard = .{};
    const context = i.context(false);
    context.enable(true);
    _ = try bind(context, .key(.w), .{}, .{ .held = true }, &moved);
    _ = try bind(context, .key(.leftShift), .{}, .{ .held = true }, &faster);
    try testing.expectError(error.Invalid, bind(context, .key(.leftShift), .{}, .{}, &told));
    _ = try bind(context, .key(.e), .{}, .{ .passthrough = true }, &shared);
    _ = push(p, keyboard, &told, &held);

    _ = press(&h, .key(.leftShift), true);
    _ = press(&h, .key(.w), true);
    _ = press(&h, .key(.w), false);
    _ = press(&h, .key(.leftShift), false);
    _ = press(&h, .key(.e), true);
    _ = press(&h, .key(.e), false);
    h.present();
    try testing.expectEqualStrings("pR", moved.got());
    try testing.expectEqualStrings("pR", faster.got());
    try testing.expectEqualStrings("pR", shared.got());
    try testing.expect(shared.last.to != .binding);
    try testing.expectEqualStrings("pR", held.got());
}

/// Waits on a binding's presses in a task.
const Waiter = struct {
    binding: W.Binding,
    first: W.InputError.Error!void = error.Cancelled,
    second: W.InputError.Error!void = error.Cancelled,
    done: os.atomic.Value(u32) = .init(0),

    fn run(w: *Waiter) void {
        w.first = w.binding.next();
        w.done.store(1, .release);
        w.second = w.binding.next();
        w.done.store(2, .release);
    }

    /// Presses `key` each frame, as the task may not be waiting yet.
    fn until(w: *Waiter, h: *Harness, step: u32, key: ?Ui.Key) !void {
        for (0..5000) |_| {
            if (w.done.load(.acquire) >= step) return;
            if (key) |k| for ([_]bool{ true, false }) |down| {
                _ = press(h, .key(k), down);
            }
            h.present();
            os.thread.sleepMs(1);
        }
        return error.NeverDone;
    }
};

test "a binding's next press is waited for, till it's unbound" {
    var h: Harness = undefined;
    try h.init(true);
    defer h.deinit();
    const p = &h.plugins[0];
    var heard: Heard = .{};
    const context = p.input().context(false);
    context.enable(true);
    var w: Waiter = .{ .binding = try bind(context, .key(.g), .{}, .{}, &heard) };
    const tasks: W.Tasks = .from(&p.tasks);
    try testing.expect(tasks.spawn(.init(&w, Waiter.run)));
    for (0..20) |_| h.present();
    try testing.expectEqual(0, w.done.load(.acquire));
    try w.until(&h, 1, .g);
    try w.first;
    w.binding.drop();
    try w.until(&h, 2, null);
    try testing.expectError(error.Unbound, w.second);
}

test "withheld controllers stay the game's" {
    var h: Harness = undefined;
    try h.init(true);
    defer h.deinit();
    const i = h.plugins[0].input();
    var heard: Heard = .{};
    var told: Heard = .{};
    _ = push(&h.plugins[0], .{ .takes = .{ .pads = true } }, &told, &heard);
    try testing.expect(!i.gameHas(.pad));
    const withheld = h.plugins[1].input().withholdPads();
    h.present();
    try testing.expect(i.gameHas(.pad));
    withheld.drop();
    h.present();
    try testing.expect(!i.gameHas(.pad));
    try testing.expectEqualStrings("g", told.got());
}

const Turns = struct {
    input: *Input,
    other: W.OtherUi,
    order: std.ArrayList(u8) = .empty,

    fn draw(ctx: *anyopaque) void {
        const t: *Turns = @ptrCast(@alignCast(ctx));
        t.order.append(testing.allocator, 'W') catch {};
    }

    fn theirs(t: *Turns, is_under_mouse: bool) !void {
        t.other.draws(is_under_mouse);
        try t.order.append(testing.allocator, 'o');
        t.other.drawn();
    }

    /// Draws a frame and checks `order`: `o` is theirs, `W` ours, and `|` is when ours is built.
    fn frame(t: *Turns, is_after: bool, is_under_mouse: bool, order: []const u8) !void {
        t.order.clearRetainingCapacity();
        if (!is_after) try t.theirs(is_under_mouse);
        t.input.deliver();
        t.input.built = .{ .ctx = t, .draw = draw };
        try t.order.append(testing.allocator, '|');
        if (t.input.drawsNow()) draw(t);
        if (is_after) try t.theirs(is_under_mouse);
        t.input.shown();
        try testing.expectEqualStrings(order, t.order.items);
    }

    fn press(t: *Turns, is_after: bool, is_under_mouse: bool, order: []const u8) !void {
        Input.setDraggingForTests(true);
        defer Input.setDraggingForTests(false);
        try t.frame(is_after, is_under_mouse, order);
    }
};

test "another UI goes over ours as it's clicked and under as ours is, whichever draws first" {
    var h: Harness = undefined;
    try h.init(true);
    defer h.deinit();
    defer Input.setDraggingForTests(false);
    const i = &h.display.input;
    var t: Turns = .{ .input = i, .other = h.plugins[0].overlay().share() };
    defer t.order.deinit(testing.allocator);
    defer i.built = null;
    // The other UI draws before ours
    try t.frame(false, false, "o|W");
    try t.frame(false, true, "o|W");
    // Too late to go under it in the frame of the click
    try t.press(false, true, "o|W");
    try t.frame(false, true, "Wo|");
    try t.frame(false, false, "Wo|");
    i.raise();
    try t.frame(false, false, "o|W");
    // It draws after ours, known from its last frame
    try t.frame(true, false, "|Wo");
    try t.frame(true, false, "|oW");
    try t.frame(true, true, "|oW");
    try t.press(true, true, "|Wo");
    try t.frame(true, false, "|Wo");
    i.raise();
    try t.frame(true, false, "|oW");
    // It only hears of the mouse after the press
    try t.press(true, false, "|oW");
    try t.frame(true, true, "|oW");
    try t.frame(true, false, "|Wo");
    i.raise();
    // Dragging onto it changes nothing
    Input.setDraggingForTests(true);
    for (0..6) |_| try t.frame(true, false, "|oW");
    for (0..3) |_| try t.frame(true, true, "|oW");
    Input.setDraggingForTests(false);
    try t.frame(true, false, "|oW");
    // Without it, ours is drawn once built
    t.other.drop();
    i.deliver();
    try testing.expect(i.drawsNow());
    i.shown();
}

test "the UI on top has the mouse" {
    var h: Harness = undefined;
    try h.init(true);
    defer h.deinit();
    defer Input.setDraggingForTests(false);
    const api = h.plugins[0].input();
    const i = &h.display.input;
    defer i.built = null;
    var heard: Heard = .{};
    var told: Heard = .{};
    const mode = push(&h.plugins[0], .{ .takes = .{ .mouse = true } }, &told, &heard);
    var t: Turns = .{ .input = i, .other = h.plugins[0].overlay().share() };
    defer t.order.deinit(testing.allocator);
    for ([_]bool{ false, true }) |is_after| {
        i.raise();
        try t.frame(is_after, false, if (is_after) "|Wo" else "o|W");
        try t.frame(is_after, true, if (is_after) "|oW" else "o|W");
        try testing.expect(!api.otherHasMouse() and !t.other.hasMouse() and !api.gameHas(.mouse));
        try t.press(is_after, true, if (is_after) "|Wo" else "o|W");
        const under = if (is_after) "|Wo" else "Wo|";
        try t.frame(is_after, true, under);
        try testing.expect(api.otherHasMouse() and t.other.hasMouse() and api.gameHas(.mouse));
        // A drag stays with its UI
        try t.press(is_after, false, under);
        try testing.expect(api.otherHasMouse());
        try t.frame(is_after, false, under);
        try t.frame(is_after, false, under);
        try testing.expect(!api.otherHasMouse() and !api.gameHas(.mouse));
    }
    // Ours while a mode holds the mouse to turn
    try t.frame(true, true, "|Wo");
    try t.frame(true, true, "|Wo");
    try testing.expect(api.otherHasMouse());
    mode.set(.{ .takes = .{ .mouse = true }, .holdMouse = true });
    try t.frame(true, true, "|Wo");
    try testing.expect(!api.otherHasMouse() and !t.other.hasMouse());
    mode.set(.{ .takes = .{ .mouse = true } });
    try t.frame(true, true, "|Wo");
    try testing.expect(api.otherHasMouse());
    // A UI no longer drawn loses the mouse
    i.deliver();
    i.shown();
    i.deliver();
    try testing.expect(!api.otherHasMouse());
    i.shown();
    t.other.drop();
}

test "what a plugin presses is let go as it's dropped, and one it can't says why" {
    var h: Harness = undefined;
    try h.init(true);
    defer h.deinit();
    defer lib.Focus.setForegroundForTests(null);
    const i = h.plugins[0].input();
    const e = Control.key(.e).api();
    try testing.expectError(error.NotInFront, i.press(e));
    const game: window.Handle = @fromBackingInt(0x10);
    // Only what sending uses
    var hooked: lib.Input = .{ .allocator = testing.allocator, .listener = undefined, .router = h.display.input.unhooked, .task_msg = 0, .game_window = .init(0x10) };
    defer hooked.sender.deinit();
    h.display.input.hooked = &hooked;
    defer h.display.input.hooked = null;
    lib.Focus.setForegroundForTests(game);
    try testing.expectError(error.Invalid, i.press(Control.padButton(0, .a).api()));
    try testing.expectError(error.NoPad, i.rumble(9, 1, 1));
    const sent = &hooked.sender.sent_for_tests;
    const held = try i.press(e);
    try testing.expectEqual(1, sent.items.len);
    held.drop();
    try testing.expectEqual(2, sent.items.len);
    try i.tap(e);
    try testing.expectEqual(4, sent.items.len);
    try i.turn(.wheelY, 1);
    try testing.expectEqual(5, sent.items.len);
}

test "holds say who has what" {
    var h: Harness = undefined;
    try h.init(true);
    defer h.deinit();
    const first = &h.plugins[0];
    const i = first.input();
    var heard: Heard = .{};
    var told: Heard = .{};
    _ = push(first, keyboard, &told, &heard);
    _ = push(&h.plugins[1], .{ .cursor = true }, &told, &heard);
    const context = i.context(false);
    _ = try bind(context, .key(.f8), .{ .ctrl = true }, .{}, &heard);
    _ = try bind(context, .key(.escape), .{}, .{}, &heard);
    _ = i.setGameMouse(.point);
    _ = h.plugins[1].input().setGameMouse(.look);
    _ = press(&h, .key(.a), true);

    const holds = i.holds();
    try testing.expectEqual(5, holds.len);
    try testing.expect(holds[0].kind == .mode and !holds[0].active and holds[0].mode.get().?.takes.keyboard);
    try testing.expectEqualStrings("example.second", holds[1].plugin.slice());
    try testing.expect(holds[1].active and holds[1].mode.get().?.cursor);
    try testing.expect(holds[2].kind == .context and !holds[2].active);
    try testing.expectEqualStrings("Ctrl+F8, Escape", holds[2].chords.slice());
    try testing.expect(holds[3].kind == .gameMouse and holds[3].gameMouse.get() == .point and !holds[3].active);
    try testing.expect(holds[4].active and holds[4].gameMouse.get() == .look);

    const held = i.allHeld();
    try testing.expectEqual(1, held.len);
    try testing.expectEqual(.a, held[0].get().?.key);
    try testing.expect(!i.isTyping());
}

test "a plugin that stops vibration is said to till it's dropped" {
    var h: Harness = undefined;
    try h.init(true);
    defer h.deinit();
    const i = h.plugins[0].input();
    const stopped = i.stopRumble();
    const holds = i.holds();
    try testing.expectEqual(1, holds.len);
    try testing.expect(holds[0].kind == .rumbleStopped and holds[0].active);
    stopped.drop();
    try testing.expectEqual(0, i.holds().len);
}

test "chords are named as they read" {
    var h: Harness = undefined;
    try h.init(true);
    defer h.deinit();
    const i = h.plugins[0].input();
    const chord = i.chord("ctrl+F8").?;
    try testing.expectEqual(.f8, chord.control.get().?.key);
    try testing.expect(chord.mods.ctrl and !chord.mods.shift);
    try testing.expectEqualStrings("Ctrl+F8", i.chordText(chord));
    try testing.expectEqualStrings("[[key:Ctrl+F8]]", i.chordMark(chord));
    try testing.expect(i.chord("Nothing") == null);
}

/// A game window, seen by a plugin's observer.
const Focused = struct {
    h: Harness = undefined,
    game: window.Handle = undefined,
    heard: Heard = .{},

    fn init(f: *Focused) !void {
        try f.initWith(try window.createHidden());
    }

    /// `game` is destroyed with it.
    fn initWith(f: *Focused, game: window.Handle) !void {
        f.* = .{ .game = game };
        try f.h.init(true);
        f.h.display.input.start();
        _ = f.h.plugins[0].input().observe(.init(&f.heard, Heard.event));
        // As if seen on a frame
        f.h.display.input.attach(f.game);
        f.h.present();
    }

    fn deinit(f: *Focused) void {
        f.h.deinit();
        window.destroy(f.game);
    }

    fn active(f: *Focused) bool {
        window.pump();
        return f.h.display.input.hooked.?.focus.?.game_active.load(.acquire);
    }

    /// As Windows does when another program's window activates.
    fn lose(f: *Focused) void {
        _ = window.send(f.game, M.WM_ACTIVATE, 0, 0);
        _ = window.send(f.game, M.WM_ACTIVATEAPP, 0, 1234);
        _ = window.send(f.game, M.WM_KILLFOCUS, 0, 0);
    }
};

test "ours losing focus to another program: observers hear first, the game frames later" {
    var f: Focused = undefined;
    try f.init();
    defer f.deinit();
    f.h.display.input.windowsDeactivated(0);
    window.pump();
    f.h.frame();
    try testing.expectEqualStrings("f", f.heard.got());
    f.h.shown();
    try testing.expect(f.active());
    // A whole frame has passed since it was queued
    f.h.present();
    try testing.expect(!f.active());
}

test "the cursor shows over the game while another window's in front, and is the game's otherwise" {
    var f: Focused = undefined;
    try f.init();
    defer f.deinit();
    defer lib.Focus.setForegroundForTests(null);
    const want = &f.h.display.input.hooked.?.cursor_want;
    // No window is in front while Windows switches
    for ([_]?window.Handle{ f.game, @fromBackingInt(0x10), null, f.game }, [_]lib.Input.CursorWant{ .game, .shown, .game, .game }) |front, wanted| {
        lib.Focus.setForegroundForTests(front);
        f.h.frame();
        try testing.expectEqual(wanted, want.load(.acquire));
    }
}

test "the game losing focus to another program is held back till observers have had a frame" {
    var f: Focused = undefined;
    try f.init();
    defer f.deinit();
    const router = f.h.display.input.router();
    // A click on another program, seen before Windows switches. The release goes there
    const click: Control = .mouseButton(.left);
    _ = router.press(.{ .source = .rawInput }, click, true, false);
    f.lose();
    try testing.expect(f.active());
    try testing.expect(!router.isHeld(click));
    f.h.frame();
    // The press is released before observers hear the focus is gone
    try testing.expectEqualStrings("psf", f.heard.got());
    f.h.shown();
    try testing.expect(f.active());
    f.h.present();
    try testing.expect(!f.active());
    try testing.expectEqualStrings("", f.heard.got());
}

/// A game that stops being topmost on losing focus. Without `SWP_NOACTIVATE` that would activate it again.
const Topmost = struct {
    var original: isize = 0;
    var flags: ?M.SET_WINDOW_POS_FLAGS = null;

    fn proc(hwnd: F.HWND, msg: u32, wparam: F.WPARAM, lparam: F.LPARAM) callconv(.winapi) F.LRESULT {
        if (msg == M.WM_ACTIVATEAPP and @backingInt(wparam) == 0) _ = M.SetWindowPos(hwnd, M.HWND_NOTOPMOST, 0, 0, 0, 0, .{ .SWP_NOMOVE = true, .SWP_NOSIZE = true });
        if (msg == M.WM_WINDOWPOSCHANGING) flags = @as(*const M.WINDOWPOS, @ptrFromInt(@as(usize, @bitCast(@backingInt(lparam))))).flags;
        return M.CallWindowProcW(@ptrFromInt(@as(usize, @bitCast(original))), hwnd, msg, wparam, lparam);
    }
};

test "a loss given late can't activate the game again" {
    var f: Focused = undefined;
    try f.init();
    defer f.deinit();
    // Under our hook, like a game's own
    try testing.expect(f.h.display.input.hooked.?.detach());
    Topmost.flags = null;
    Topmost.original = window.setLong(f.game, .GWLP_WNDPROC, @bitCast(@intFromPtr(&Topmost.proc)));
    f.h.display.input.attach(f.game);
    f.lose();
    try testing.expectEqual(null, Topmost.flags);
    f.h.present();
    f.h.present();
    try testing.expect(!f.active());
    try testing.expect(Topmost.flags.?.SWP_NOACTIVATE);
    // Other calls are unchanged. Last, as it may activate the window
    _ = M.SetWindowPos(f.game, sys.none(F.HWND), 0, 0, 0, 0, .{ .SWP_NOMOVE = true, .SWP_NOSIZE = true, .SWP_NOZORDER = true });
    try testing.expect(!Topmost.flags.?.SWP_NOACTIVATE);
}

test "a topmost game told late that it lost the focus goes behind what's in front" {
    var f: Focused = undefined;
    try f.initWith(try window.createHiddenTopmost());
    defer f.deinit();
    defer lib.Focus.setForegroundForTests(null);
    try testing.expect(f.h.display.input.hooked.?.detach());
    Topmost.original = window.setLong(f.game, .GWLP_WNDPROC, @bitCast(@intFromPtr(&Topmost.proc)));
    f.h.display.input.attach(f.game);
    // A window on the game's thread would count as the game
    const thread = try window.Thread.start(testing.allocator, .{});
    defer thread.stop();
    const program = try window.Window.create(testing.allocator, thread, .{}, .{ .ctx = &f, .func = unheard });
    defer program.destroy();
    const other = program.handle;
    try testing.expect(window.isTopmost(f.game));
    lib.Focus.setForegroundForTests(other);
    f.lose();
    f.h.present();
    f.h.present();
    try testing.expect(!f.active());
    try testing.expect(!window.isTopmost(f.game));
    try testing.expect(window.isAbove(other, f.game));
}

fn unheard(_: *anyopaque, _: *window.Window, _: *const window.Message) ?isize {
    return null;
}

const Visitor = struct {
    tasks: W.Tasks,
    thread: u32 = 0,
    after_sleep: u32 = 0,
    on_window: bool = false,
    came_back: bool = false,
    result: anyerror!void = {},
    done: os.atomic.Value(bool) = .init(false),

    fn run(v: *Visitor) void {
        v.result = v.go();
        v.done.store(true, .release);
    }

    fn go(v: *Visitor) !void {
        try v.tasks.withinWindow(.init(v, there));
        v.came_back = !v.tasks.isOnWindow();
    }

    fn there(v: *Visitor) void {
        v.thread = os.thread.currentId();
        v.on_window = v.tasks.isOnWindow();
        _ = v.tasks.sleep(1);
        v.after_sleep = os.thread.currentId();
    }

    /// Pumps the window's messages until it's done, without frames.
    fn wait(v: *Visitor) !void {
        for (0..5000) |_| {
            if (v.done.load(.acquire)) return;
            window.pump();
            os.thread.sleepMs(1);
        }
        return error.NeverDone;
    }
};

test "work runs on the game window's thread and is waited for, on fibers or threads, and needs a window" {
    for ([_]bool{ true, false }) |on_fibers| {
        var f: Focused = undefined;
        try f.init();
        defer f.deinit();
        if (!on_fibers) _ = f.h.fibers.disable();
        var v: Visitor = .{ .tasks = .from(&f.h.plugins[0].tasks) };
        try testing.expect(v.tasks.spawn(.init(&v, Visitor.run)));
        try v.wait();
        try v.result;
        const me = os.thread.currentId();
        try testing.expectEqual([2]u32{ me, me }, .{ v.thread, v.after_sleep });
        try testing.expect(v.on_window and v.came_back);

        try testing.expect(f.h.display.input.hooked.?.detach());
        v = .{ .tasks = v.tasks };
        try testing.expect(v.tasks.spawn(.init(&v, Visitor.run)));
        try v.wait();
        try testing.expectError(error.NoFrames, v.result);
    }
}

/// Pumps messages from inside work on the window's thread, like a game's dialog.
const Pumper = struct {
    tasks: W.Tasks,
    inner: *Visitor,
    nested: bool = true,
    done: os.atomic.Value(bool) = .init(false),

    fn run(p: *Pumper) void {
        defer p.done.store(true, .release);
        p.tasks.withinWindow(.init(p, pump)) catch return;
    }

    fn pump(p: *Pumper) void {
        if (!p.tasks.spawn(.init(p.inner, Visitor.run))) return;
        for (0..20) |_| {
            window.pump();
            os.thread.sleepMs(1);
        }
        p.nested = p.inner.thread != 0;
    }
};

test "work on the window's thread that takes messages has no other run inside it" {
    var f: Focused = undefined;
    try f.init();
    defer f.deinit();
    const p = &f.h.plugins[0];
    var v: Visitor = .{ .tasks = .from(&p.tasks) };
    var outer: Pumper = .{ .tasks = v.tasks, .inner = &v };
    try testing.expect(v.tasks.spawn(.init(&outer, Pumper.run)));
    for (0..5000) |_| {
        if (outer.done.load(.acquire)) break;
        window.pump();
        os.thread.sleepMs(1);
    }
    try testing.expect(outer.done.load(.acquire) and !outer.nested);
    f.h.present();
    try v.wait();
    try v.result;
    try testing.expectEqual(os.thread.currentId(), v.thread);
}
