//! Decides who gets each input when it arrives. A press stays with its owner until released. One per process, read without locks.
//! The game's window and ours report presses separately, and each ends only its own.

const Router = @This();

const std = @import("std");
const os = @import("lib_os");
const math = @import("lib_math");
const input = @import("root.zig");

const W = input.W;
const Ui = @import("wraith_ui").Wraith.Ui;
const Control = input.Control;
const Device = W.InputDevice;
const Origin = input.Origin;
const Atomic = os.atomic.Value;

pub const Owner = input.Owner;
pub const game: Owner = 0;

/// Taken from its owner mid-press, so it's hidden from everyone until released.
pub const nobody: Owner = std.math.maxInt(Owner);

/// Input for our own windows that no binding takes. Captures never take it, as they're for the game's.
pub const ours: Owner = std.math.maxInt(Owner) - 1;

/// Hears everything routed, in order. Runs under the router's lock, so queue it and don't route.
pub const Sink = struct {
    ctx: *anyopaque,
    func: *const fn (ctx: *anyopaque, event: *const Event) void,
};

/// An input sent to `owner`. `also` gets it too, from a binding that passes it through.
pub const Event = struct { owner: Owner, also: Owner = nobody, input: W.InputEvent };

/// Who takes a press, and whether it still reaches its normal receiver.
pub const Claimed = struct { owner: Owner, through: bool = false };

/// Takes a press before captures do, like a binding. Called often and on any thread, so keep it quick.
pub const Claim = struct {
    ctx: *anyopaque,
    func: *const fn (ctx: *anyopaque, control: Control, mods: Ui.Mods, origin: *const Origin) ?Claimed,
};

const held_bit: u32 = 1 << 16;

/// Its press was claimed.
const claimed_bit: u32 = 1 << 17;

/// Pressed in one of our windows, so the game's side doesn't end it.
const ours_bit: u32 = 1 << 18;
const no_key = std.math.maxInt(u32);

sink: Sink,
claim: ?Claim = null,

/// Writers', as reads go without.
lock: os.sync.Mutex = .{},

/// Per button: its owner, and whether it's held.
slots: [Control.count]Atomic(u32) = @splat(.init(game)),

/// Per button, whoever passed its press through, else `nobody`. Under `lock`.
also: [Control.count]Owner = @splat(nobody),

/// Who has each device, so gets its presses and axes.
captured: [input.members(Device).len]Atomic(Owner) = @splat(.init(game)),

/// One of our windows has the focus, so the game gets no mouse or keyboard.
ours_focused: Atomic(bool) = .init(false),

/// The last pressed key, whose owner gets its text.
last_key: Atomic(u32) = .init(no_key),

/// Per wheel, y then x: what one API told of that another may yet tell of again.
wheels: [2]Turned = .{ .{}, .{} },

/// The last move told of, or null once the focus is lost. Under `lock`.
last_move: ?Move = null,

/// Raw input and messages each tell of a turn, this soon after each other.
const wheel_echo_ms = 250;

const Move = struct { owner: Owner, window: usize, at: math.Point, screen: math.Point };

const Turned = struct { left: f32 = 0, source: W.InputSource = .injected, at: u64 = 0 };

/// A button changed, from any API. `repeat` is auto-repeat. Duplicate reports from other APIs are ignored. True if the game sees it.
pub fn press(r: *Router, origin: Origin, control: Control, down: bool, repeat: bool) bool {
    std.debug.assert(control.isButton());
    r.lock.lock();
    defer r.lock.unlock();
    const slot = &r.slots[control.index()];
    const state = slot.load(.monotonic);
    const held = state & held_bit != 0;
    var owner: Owner = @truncate(state);
    var claimed = state & claimed_bit != 0;
    const mine = held and (state & ours_bit != 0) == origin.ours;
    const also = &r.also[control.index()];
    if (down) {
        if (!held) {
            owner, claimed, also.* = r.decide(control, &origin);
            slot.store(held_bit | owner | (if (claimed) claimed_bit else 0) | (if (origin.ours) ours_bit else 0), .release);
            if (control.asKey() != null) r.last_key.store(control.index(), .release);
            r.deliver(owner, .{ .press = control.api() }, origin, .{ .claimed = claimed, .also = also.* });
        } else if (repeat and mine) {
            r.deliver(owner, .{ .repeat = control.api() }, origin, .{ .claimed = claimed, .also = also.* });
        }
    } else if (mine) {
        slot.store(owner, .release);
        r.deliver(owner, .{ .release = control.api() }, origin, .{ .claimed = claimed, .also = also.* });
        also.* = nobody;
    }
    // A late up from a second API follows whoever had the press
    return owner == game;
}

/// Releases everything held when the game loses focus, as Windows sends those releases elsewhere.
pub fn letGoAll(r: *Router) void {
    r.letGo(false);
}

/// Releases everything our windows pressed, as they lost the focus, maybe to the game, which gets the releases.
pub fn letGoOurs(r: *Router) void {
    r.letGo(true);
}

fn letGo(r: *Router, only_ours: bool) void {
    r.lock.lock();
    defer r.lock.unlock();
    r.last_move = null;
    const origin: Origin = .{ .time = @truncate(os.time.ticks()), .ours = only_ours };
    for (&r.slots, 0..) |*slot, i| {
        const state = slot.load(.monotonic);
        if (state & held_bit == 0 or (only_ours and state & ours_bit == 0)) continue;
        const owner: Owner = @truncate(state);
        slot.store(owner, .release);
        r.deliver(owner, .{ .release = Control.fromIndex(i).api() }, origin, .{ .claimed = state & claimed_bit != 0, .synthetic = true, .also = r.also[i] });
        r.also[i] = nobody;
    }
}

/// Routes an axis to whoever has its device, or our window. True if the game sees it.
pub fn axis(r: *Router, origin: Origin, control: Control, value: f32) bool {
    std.debug.assert(!control.isButton());
    r.lock.lock();
    defer r.lock.unlock();
    const owner = r.mover(control.device(), &origin);
    const wheel = wheelOf(control);
    const fresh = if (wheel) |i| r.untold(i, origin.source, value) else value;
    if (wheel == null or fresh != 0) r.deliver(owner, .{ .axis = .{ .control = control.api(), .value = fresh } }, origin, .{});
    return owner == game;
}

fn wheelOf(control: Control) ?usize {
    if (control == Control.mouseAxis(.wheelY)) return 0;
    if (control == Control.mouseAxis(.wheelX)) return 1;
    return null;
}

/// The part of a wheel turn no other API has reported, so it's routed once. Under `lock`.
fn untold(r: *Router, i: usize, source: W.InputSource, value: f32) f32 {
    const now = os.time.ticks();
    const t = &r.wheels[i];
    const recent = now -% t.at < wheel_echo_ms and std.math.sign(t.left) == std.math.sign(value);
    if (recent and t.source != source) {
        // Another API's turn, told again
        if (@abs(value) <= @abs(t.left) + 1e-4) {
            t.left -= value;
            return 0;
        }
        const rest = value - t.left;
        t.* = .{ .left = rest, .source = source, .at = now };
        return rest;
    }
    t.* = .{ .left = if (recent) t.left + value else value, .source = source, .at = now };
    return value;
}

/// Routes text: to the owner of the key that typed it while held, else to whoever has the keyboard.
pub fn text(r: *Router, origin: Origin, char: u21) bool {
    r.lock.lock();
    defer r.lock.unlock();
    const last = r.last_key.load(.acquire);
    const state = if (last != no_key) r.slots[last].load(.acquire) else 0;
    const held = state & held_bit != 0;
    const owner: Owner = if (held) @truncate(state) else r.holder(.keyboard, &origin);
    r.deliver(owner, .{ .text = char }, origin, .{ .claimed = held and state & claimed_bit != 0 });
    return owner == game;
}

/// Reports a cursor move to whoever has the mouse. `at` is in the client area, `screen` on the screen.
pub fn cursor(r: *Router, origin: Origin, at: math.Point, screen: math.Point) bool {
    r.lock.lock();
    defer r.lock.unlock();
    const owner = r.mover(.mouse, &origin);
    const move: Move = .{ .owner = owner, .window = origin.window, .at = at, .screen = screen };
    // Windows sends moves that go nowhere, as when a game puts the cursor back where it is
    if (r.last_move) |last| if (std.meta.eql(last, move)) return owner == game;
    r.last_move = move;
    r.deliver(owner, .{ .cursor = .{ .at = at, .screen = screen } }, origin, .{});
    return owner == game;
}

/// Gives `device` to `owner`, or back with `game`. Buttons held by the last holder are released.
pub fn capture(r: *Router, device: Device, owner: Owner) void {
    r.lock.lock();
    defer r.lock.unlock();
    const last = r.slotOf(device).swap(owner, .acq_rel);
    if (last == owner) return;
    const origin: Origin = .{ .time = @truncate(os.time.ticks()) };
    const from, const to = Control.range(device);
    for (from..to) |i| {
        const slot = &r.slots[i];
        const state = slot.load(.monotonic);
        const was: Owner = @truncate(state);
        if (state & held_bit == 0 or (was != game and was != last)) continue;
        slot.store(held_bit | nobody | (state & ours_bit), .release);
        r.deliver(was, .{ .release = Control.fromIndex(i).api() }, origin, .{ .synthetic = true });
    }
}

/// `owner` is gone: its devices go back to the game, and its held keys to `nobody`, silently.
pub fn drop(r: *Router, owner: Owner) void {
    std.debug.assert(owner != game and owner != nobody);
    r.lock.lock();
    defer r.lock.unlock();
    for (&r.captured) |*c| _ = c.cmpxchgStrong(owner, game, .acq_rel, .monotonic);
    for (&r.slots) |*slot| {
        const state = slot.load(.monotonic);
        if (state & held_bit != 0 and @as(Owner, @truncate(state)) == owner) slot.store(held_bit | nobody | (state & ours_bit), .release);
    }
    for (&r.also) |*also| if (also.* == owner) {
        also.* = nobody;
    };
}

/// Whether the game should see `control`. A button that's up goes by who'd get its press.
pub fn gameSees(r: *const Router, control: Control) bool {
    if (!control.isButton()) return r.capturer(control.device()) == game;
    const state = r.slots[control.index()].load(.acquire);
    if (state & held_bit != 0) return @as(Owner, @truncate(state)) == game;
    // Ours has the focus, so the press may be ours but not reported yet
    if (!r.gameHas(control.device())) return false;
    return r.decide(control, &.{})[0] == game;
}

/// Whether the game had `control`'s last press, held or not: so whether it should see its release.
pub fn gameHad(r: *const Router, control: Control) bool {
    return @as(Owner, @truncate(r.slots[control.index()].load(.acquire))) == game;
}

/// Whether the game should see `device`'s axes, and presses yet to come.
pub fn gameHas(r: *const Router, device: Device) bool {
    if ((device == .mouse or device == .keyboard) and r.ours_focused.load(.acquire)) return false;
    return r.capturer(device) == game;
}

pub fn isHeld(r: *const Router, control: Control) bool {
    return r.slots[control.index()].load(.acquire) & held_bit != 0;
}

/// Null if it's up.
pub fn ownerOf(r: *const Router, control: Control) ?Owner {
    const state = r.slots[control.index()].load(.acquire);
    return if (state & held_bit != 0) @truncate(state) else null;
}

pub fn capturer(r: *const Router, device: Device) Owner {
    return @constCast(r).slotOf(device).load(.acquire);
}

/// A missing device counts as a controller.
fn slotOf(r: *Router, device: Device) *Atomic(Owner) {
    return &r.captured[
        switch (device) {
            .keyboard => 0,
            .mouse => 1,
            else => 2,
        }
    ];
}

/// Held, whoever has them.
pub fn mods(r: *const Router) Ui.Mods {
    return .{
        .ctrl = r.isHeld(.key(.leftCtrl)) or r.isHeld(.key(.rightCtrl)),
        .shift = r.isHeld(.key(.leftShift)) or r.isHeld(.key(.rightShift)),
        .alt = r.isHeld(.key(.leftAlt)) or r.isHeld(.key(.rightAlt)),
        .super = r.isHeld(.key(.leftSuper)) or r.isHeld(.key(.rightSuper)),
    };
}

/// Who'd get a press of `control` right now, and whether a claim takes it or passes it through.
fn decide(r: *const Router, control: Control, origin: *const Origin) struct { Owner, bool, Owner } {
    const holds = r.holder(control.device(), origin);
    if (r.claim) |c| if (c.func(c.ctx, control, r.mods(), origin)) |by| {
        return if (by.through) .{ holds, false, by.owner } else .{ by.owner, true, nobody };
    };
    return .{ holds, false, nobody };
}

/// Whoever has `device` for input sent to `origin`: our windows have their own.
fn holder(r: *const Router, device: Device, origin: *const Origin) Owner {
    return if (origin.ours) ours else r.capturer(device);
}

/// Like `holder`, for movement. Nobody if one of our windows has the focus and the game would get it.
fn mover(r: *const Router, device: Device, origin: *const Origin) Owner {
    const has = r.holder(device, origin);
    return if (has == game and !r.gameHas(device)) nobody else has;
}

fn deliver(r: *Router, owner: Owner, what: W.InputWhat.Value, origin: Origin, how: struct { synthetic: bool = false, claimed: bool = false, also: Owner = nobody }) void {
    r.sink.func(r.sink.ctx, &.{ .owner = owner, .also = how.also, .input = .{
        .what = .of(what),
        .to = if (how.claimed) .binding else switch (owner) {
            game => .game,
            ours => .window,
            nobody => .nobody,
            else => .mode,
        },
        .window = origin.window,
        .time = origin.time,
        .source = origin.source,
        .ours = origin.ours,
        .synthetic = how.synthetic,
    } });
}

/// For tests that route nothing.
pub const for_tests: Router = .{ .sink = .{ .ctx = undefined, .func = ignored } };

fn ignored(_: *anyopaque, _: *const Event) void {}

const tests = struct {
    const testing = std.testing;
    const w: Control = .key(.w);
    const f8: Control = .key(.f8);
    const wheel: Control = .mouseAxis(.wheelY);
    const ctrl: Control = .key(.leftCtrl);
    const cam: Owner = 1;
    const ui: Owner = 2;
    const wraith: Owner = 3;

    const Log = struct {
        items: [32]Event = undefined,
        len: usize = 0,

        fn add(ctx: *anyopaque, event: *const Event) void {
            const self: *Log = @ptrCast(@alignCast(ctx));
            self.items[self.len] = event.*;
            self.len += 1;
        }

        fn take(self: *Log) []const Event {
            defer self.len = 0;
            return self.items[0..self.len];
        }

        fn router(self: *Log) Router {
            return .{ .sink = .{ .ctx = self, .func = add } };
        }
    };

    fn expectRouted(event: Event, owner: Owner, what: W.InputWhat.Value, synthetic: bool) !void {
        try testing.expectEqual(owner, event.owner);
        const got = event.input.what.get().?;
        try testing.expectEqual(std.meta.activeTag(what), std.meta.activeTag(got));
        switch (what) {
            .press, .release => |c| try testing.expectEqual(Control.of(c).?, Control.of(if (got == .press) got.press else got.release).?),
            .axis => |a| {
                try testing.expectEqual(Control.of(a.control).?, Control.of(got.axis.control).?);
                try testing.expectEqual(a.value, got.axis.value);
            },
            else => unreachable,
        }
        try testing.expectEqual(synthetic, event.input.synthetic);
    }

    test "the game owns what nobody takes" {
        var log: Log = .{};
        var r = log.router();
        try testing.expect(r.press(.{}, w, true, false));
        try testing.expect(r.gameSees(w) and r.isHeld(w));
        try testing.expect(r.press(.{}, w, false, false));
        const seen = log.take();
        try testing.expectEqual(2, seen.len);
        try expectRouted(seen[0], game, .{ .press = w.api() }, false);
        try expectRouted(seen[1], game, .{ .release = w.api() }, false);
    }

    test "all held let go as focus is lost, so the next press isn't taken for the same one" {
        var log: Log = .{};
        var r = log.router();
        const click: Control = .mouseButton(.left);
        _ = r.press(.{}, click, true, false);
        _ = log.take();
        r.letGoAll();
        const seen = log.take();
        try testing.expectEqual(1, seen.len);
        try expectRouted(seen[0], game, .{ .release = click.api() }, true);
        try testing.expect(!r.isHeld(click));
        _ = r.press(.{}, click, true, false);
        try testing.expectEqual(1, log.take().len);
    }

    test "a capture's held presses end with it, hidden until released" {
        var log: Log = .{};
        var r = log.router();
        r.capture(.keyboard, cam);
        try testing.expect(!r.press(.{}, w, true, false));
        try testing.expect(!r.gameSees(w));
        // Up, but its press would be the capture's, which a poll mustn't see early
        try testing.expect(!r.gameSees(f8));
        r.capture(.keyboard, game);
        _ = log.take();
        // It belonged to the last holder, so they get a release and the real one is dropped
        try testing.expectEqual(cam, log.items[0].owner);
        try testing.expect(!r.gameSees(w));
        try testing.expect(!r.press(.{}, w, false, false));
        try testing.expect(r.gameSees(w));
        try testing.expect(r.press(.{}, w, true, false));
    }

    test "a capture takes held buttons from the game, which is told they're up" {
        var log: Log = .{};
        var r = log.router();
        _ = r.press(.{}, w, true, false);
        _ = log.take();
        r.capture(.keyboard, cam);
        var seen = log.take();
        try testing.expectEqual(1, seen.len);
        try expectRouted(seen[0], game, .{ .release = w.api() }, true);
        try testing.expect(!r.gameSees(w));
        // Nobody had its press, so nobody gets its release
        try testing.expect(!r.press(.{}, w, false, false));
        seen = log.take();
        try expectRouted(seen[0], nobody, .{ .release = w.api() }, false);
        try testing.expect(!r.press(.{}, w, true, false));
        try testing.expectEqual(cam, log.take()[0].owner);
    }

    test "a capture passing to another tells the last holder" {
        var log: Log = .{};
        var r = log.router();
        r.capture(.keyboard, cam);
        _ = r.press(.{}, w, true, false);
        _ = log.take();
        r.capture(.keyboard, ui);
        const seen = log.take();
        try testing.expectEqual(1, seen.len);
        try expectRouted(seen[0], cam, .{ .release = w.api() }, true);
        try testing.expectEqual(nobody, r.ownerOf(w).?);
    }

    const Reserved = struct {
        fn claim(_: *anyopaque, control: Control, m: Ui.Mods, _: *const Origin) ?Claimed {
            return if (control == f8 and m == Ui.Mods{ .ctrl = true }) .{ .owner = wraith } else null;
        }
    };

    const Through = struct {
        fn claim(_: *anyopaque, control: Control, _: Ui.Mods, _: *const Origin) ?Claimed {
            return if (control == w) .{ .owner = wraith, .through = true } else null;
        }
    };

    test "a press passed through goes where it would, and its binding hears it too" {
        var log: Log = .{};
        var r = log.router();
        r.claim = .{ .ctx = undefined, .func = Through.claim };
        r.capture(.keyboard, cam);
        _ = r.press(.{}, w, true, false);
        _ = r.press(.{}, w, false, false);
        const seen = log.take();
        try testing.expectEqual(2, seen.len);
        for (seen) |e| {
            try testing.expectEqual(cam, e.owner);
            try testing.expectEqual(wraith, e.also);
            try testing.expect(e.input.to != .binding);
        }
        _ = r.press(.{}, w, true, false);
        r.drop(wraith);
        _ = r.press(.{}, w, false, false);
        try testing.expectEqual(nobody, log.take()[1].also);
    }

    test "claims come before captures, with the modifiers held" {
        var log: Log = .{};
        var r = log.router();
        r.claim = .{ .ctx = undefined, .func = Reserved.claim };
        r.capture(.keyboard, cam);
        _ = r.press(.{}, f8, true, false);
        try testing.expectEqual(cam, r.ownerOf(f8).?);
        _ = r.press(.{}, f8, false, false);
        _ = r.press(.{}, ctrl, true, false);
        try testing.expect(r.mods().ctrl);
        _ = r.press(.{}, f8, true, false);
        try testing.expectEqual(wraith, r.ownerOf(f8).?);
        // A capture changing hands leaves claimed presses be
        r.capture(.keyboard, ui);
        try testing.expectEqual(wraith, r.ownerOf(f8).?);
        try testing.expectEqual(nobody, r.ownerOf(ctrl).?);
    }

    const ClaimsW = struct {
        fn claim(_: *anyopaque, control: Control, m: Ui.Mods, _: *const Origin) ?Claimed {
            return if (control == w and m == Ui.Mods{}) .{ .owner = wraith } else null;
        }
    };

    test "text goes with the key that made it, and polls see a claim before its press" {
        var log: Log = .{};
        var r = log.router();
        r.claim = .{ .ctx = undefined, .func = ClaimsW.claim };
        try testing.expect(!r.gameSees(w));
        try testing.expect(r.gameSees(f8));
        _ = r.press(.{}, w, true, false);
        try testing.expect(!r.text(.{}, 'w'));
        _ = r.press(.{}, w, false, false);
        try testing.expect(r.text(.{}, 'x'));
        r.capture(.mouse, ui);
        try testing.expect(!r.cursor(.{}, .{ .x = 1, .y = 2 }, .{ .x = 11, .y = 12 }));
        const seen = log.take();
        try testing.expectEqual(5, seen.len);
        try testing.expectEqual(wraith, seen[1].owner);
        try testing.expectEqual('w', seen[1].input.what.get().?.text);
        try testing.expectEqual(game, seen[3].owner);
        try testing.expectEqual(ui, seen[4].owner);
        const at = seen[4].input.what.get().?.cursor;
        try testing.expectEqual(2, at.at.y);
        try testing.expectEqual(12, at.screen.y);
    }

    test "nobody has the mouse's moves while a window of ours has the focus" {
        var log: Log = .{};
        var r = log.router();
        const move: Control = .mouseAxis(.moveX);
        for ([_]bool{ true, false }) |focused| {
            r.ours_focused.store(focused, .release);
            try testing.expectEqual(!focused, r.axis(.{}, move, 1));
            const seen = log.take();
            try testing.expectEqual(1, seen.len);
            try testing.expectEqual(if (focused) W.InputTo.nobody else .game, seen[0].input.to);
            try testing.expectEqual(!focused, r.cursor(.{}, .{}, .{}));
            _ = log.take();
        }
    }

    test "a move to where the cursor is already isn't told of, but the game still sees it" {
        var log: Log = .{};
        var r = log.router();
        const at: math.Point = .{ .x = 1, .y = 2 };
        for (0..3) |_| try testing.expect(r.cursor(.{}, at, at));
        try testing.expectEqual(1, log.take().len);
        // Told again in another window, to another owner, and once the focus is lost
        _ = r.cursor(.{ .window = 7 }, at, at);
        r.capture(.mouse, ui);
        _ = r.cursor(.{ .window = 7 }, at, at);
        r.letGoAll();
        _ = r.cursor(.{ .window = 7 }, at, at);
        try testing.expectEqual(3, log.take().len);
        _ = r.cursor(.{ .window = 7 }, .{ .x = 2, .y = 2 }, .{ .x = 2, .y = 2 });
        try testing.expectEqual(1, log.take().len);
    }

    test "a poll doesn't see a click on ours before it's heard, nor while it's held, but does one on the game" {
        var log: Log = .{};
        var r = log.router();
        const click: Control = .mouseButton(.left);
        r.ours_focused.store(true, .release);
        try testing.expect(!r.gameSees(click));
        _ = r.press(.{ .ours = true }, click, true, false);
        try testing.expect(!r.gameSees(click));
        _ = r.press(.{ .ours = true }, click, false, false);
        try testing.expect(!r.gameSees(click));
        // On the game's window, which then gets the focus
        try testing.expect(r.press(.{}, click, true, false));
        try testing.expect(r.gameSees(click));
        r.ours_focused.store(false, .release);
        try testing.expect(r.gameSees(click));
    }

    test "our windows' presses go to claims, else to ours, never captures, and share held keys" {
        var log: Log = .{};
        var r = log.router();
        r.claim = .{ .ctx = undefined, .func = ClaimsW.claim };
        r.capture(.keyboard, cam);
        r.capture(.mouse, cam);
        const mine: Origin = .{ .ours = true };
        try testing.expect(!r.press(mine, f8, true, false));
        try testing.expect(!r.text(mine, 'x'));
        try testing.expect(!r.cursor(mine, .{}, .{}));
        try testing.expect(!r.axis(mine, wheel, 1));
        _ = r.press(mine, w, true, false);
        _ = r.text(mine, 'w');
        _ = r.press(mine, ctrl, true, false);
        var seen = log.take();
        try testing.expectEqual(7, seen.len);
        for (seen[0..4]) |e| try testing.expectEqual(ours, e.owner);
        try testing.expect(seen[0].input.to != .binding and seen[1].input.to != .binding);
        try testing.expectEqual(wraith, seen[4].owner);
        try testing.expect(seen[4].input.to == .binding and seen[5].input.to == .binding);
        // One keyboard: a modifier held in ours is held for the game's input too
        try testing.expect(r.mods().ctrl and !r.gameSees(f8));
        // A capture changing hands leaves ours be
        r.capture(.keyboard, ui);
        try testing.expectEqual(0, log.take().len);
        try testing.expectEqual(ours, r.ownerOf(ctrl).?);
        // The game's side doesn't end our presses. Our window losing focus does
        _ = r.press(.{}, f8, false, false);
        try testing.expect(r.isHeld(f8));
        r.letGoOurs();
        seen = log.take();
        try testing.expectEqual(3, seen.len);
        for (seen) |e| {
            try testing.expect(e.input.synthetic);
            try testing.expectEqual(Control.of(e.input.what.get().?.release).? == w, e.input.to == .binding);
            try testing.expectEqual(@as(Owner, if (e.input.to == .binding) wraith else ours), e.owner);
        }
        try testing.expect(!r.isHeld(ctrl));
    }

    test "two APIs reporting one press route it once" {
        var log: Log = .{};
        var r = log.router();
        _ = r.press(.{ .source = .messages }, w, true, false);
        _ = r.press(.{ .source = .rawInput }, w, true, false);
        _ = r.press(.{ .source = .messages }, w, true, true);
        _ = r.press(.{ .source = .rawInput }, w, false, false);
        _ = r.press(.{ .source = .messages }, w, false, false);
        const seen = log.take();
        try testing.expectEqual(3, seen.len);
        try testing.expect(seen[0].input.what.tag == .press and seen[1].input.what.tag == .repeat);
        try testing.expectEqual(W.InputSource.rawInput, seen[2].input.source);
    }

    test "each side ends its own presses, as the other's APIs tell of them first" {
        var log: Log = .{};
        var r = log.router();
        const app = 1;
        const game_window = 2;
        const click: Control = .mouseButton(.left);
        _ = r.press(.{ .source = .messages, .window = app, .ours = true }, click, true, false);
        _ = r.press(.{ .source = .rawInput, .window = game_window }, click, false, false);
        // As settled, the button being up
        _ = r.press(.{}, click, false, false);
        try testing.expect(r.isHeld(click));
        _ = r.press(.{ .source = .messages, .window = app, .ours = true }, click, false, false);
        const seen = log.take();
        try testing.expectEqual(2, seen.len);
        try testing.expect(seen[1].input.what.tag == .release and seen[1].input.ours);
        try testing.expectEqual(app, seen[1].input.window);
        // Focus leaving still lets it go
        _ = r.press(.{ .source = .messages, .window = app, .ours = true }, click, true, false);
        r.letGoAll();
        try testing.expect(!r.isHeld(click));
        // The game's, likewise, isn't ended by ours, nor ours letting go
        _ = log.take();
        _ = r.press(.{}, w, true, false);
        _ = r.press(.{ .ours = true }, w, false, false);
        r.letGoOurs();
        try testing.expect(r.isHeld(w));
        _ = r.press(.{ .source = .rawInput }, w, false, false);
        try testing.expectEqual(2, log.take().len);
    }

    test "axes go to whoever has the device" {
        var log: Log = .{};
        var r = log.router();
        try testing.expect(r.axis(.{}, wheel, 1));
        r.capture(.mouse, ui);
        try testing.expect(!r.axis(.{}, wheel, -1));
        try testing.expect(!r.gameSees(wheel) and !r.gameHas(.mouse) and r.gameHas(.keyboard));
        const seen = log.take();
        try expectRouted(seen[1], ui, .{ .axis = .{ .control = wheel.api(), .value = -1 } }, false);
    }

    test "two APIs telling of one wheel turn route it once, and one alone routes it all" {
        var log: Log = .{};
        var r = log.router();
        _ = r.axis(.{ .source = .rawInput }, wheel, 1);
        _ = r.axis(.{ .source = .messages }, wheel, 1);
        _ = r.axis(.{ .source = .rawInput }, wheel, 2);
        _ = r.axis(.{ .source = .messages }, wheel, 1);
        _ = r.axis(.{ .source = .messages }, wheel, 1);
        // The other way now: one notch told by both
        _ = r.axis(.{ .source = .messages }, wheel, -1);
        _ = r.axis(.{ .source = .rawInput }, wheel, -1);
        const seen = log.take();
        try testing.expectEqual(3, seen.len);
        try testing.expectEqual(1, seen[0].input.what.get().?.axis.value);
        try testing.expectEqual(2, seen[1].input.what.get().?.axis.value);
        try testing.expectEqual(-1, seen[2].input.what.get().?.axis.value);
        try testing.expectEqual(W.InputSource.messages, seen[2].input.source);
    }

    test "dropping an owner frees its devices and hides what it held" {
        var log: Log = .{};
        var r = log.router();
        r.capture(.keyboard, cam);
        r.capture(.mouse, cam);
        _ = r.press(.{}, w, true, false);
        _ = log.take();
        r.drop(cam);
        try testing.expectEqual(0, log.take().len);
        try testing.expect(r.gameHas(.keyboard) and r.gameHas(.mouse));
        try testing.expectEqual(nobody, r.ownerOf(w).?);
    }
};

test {
    _ = tests;
}
