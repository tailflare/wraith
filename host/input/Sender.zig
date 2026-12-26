//! Keys and mouse moves sent to the game through Windows, which every API it reads sees, and controllers' motors.

const Sender = @This();

const std = @import("std");
const builtin = @import("builtin");
const os = @import("lib_os");
const input = @import("root.zig");
const messages = @import("messages.zig");
const xinput = @import("xinput.zig");

const Atomic = os.atomic.Value;
const Control = input.Control;
const Input = input.Input;
const Ui = @import("wraith_ui").Wraith.Ui;
const Keyboard = os.sys.Win32.UI.Input.KeyboardAndMouse;
const X = os.sys.Win32.UI.Input.XboxController;
const Record = Keyboard.INPUT;

/// `NotInFront` if the game isn't, or a mode has the device.
pub const Error = error{ Invalid, NotInFront };

pub const SetState = X.XInputSetState_fn;
pub const Vibration = X.XINPUT_VIBRATION;

/// A wheel notch, as Windows counts them.
const notch = 120;

/// Guards all but `any_down`.
lock: os.sync.Mutex = .{},

/// By `Control.index`.
keys: [Control.count]Held = @splat(.{}),

any_down: Atomic(bool) = .init(false),

/// What the game last set each controller's motors to.
game: [xinput.slots]Vibration = @splat(.{}),

/// Ours, which counts over the game's.
ours: [xinput.slots]?Vibration = @splat(null),

/// None runs, whoever sets it.
is_still: bool = false,

/// What tests see instead of Windows, so they press nothing on the desktop.
sent_for_tests: if (builtin.is_test) std.ArrayList(Record) else void = if (builtin.is_test) .empty else {},

const Held = struct {
    /// How many `press`es hold it.
    by: u32 = 0,

    /// Windows was told it's down. Not after the game loses the focus.
    down: bool = false,
};

fn owner(s: *Sender) *Input {
    return @alignCast(@fieldParentPtr("sender", s));
}

pub fn deinit(s: *Sender) void {
    if (builtin.is_test) s.sent_for_tests.deinit(std.testing.allocator);
}

/// Holds a key or mouse button down till as many `release`s. Any thread.
pub fn press(s: *Sender, control: Control) Error!void {
    const down = recordOf(control, true) orelse return error.Invalid;
    s.lock.lock();
    defer s.lock.unlock();
    try s.check(control);
    const k = &s.keys[control.index()];
    if (!k.down) {
        if (!s.send(down)) return error.NotInFront;
        k.down = true;
        s.any_down.store(true, .release);
    }
    k.by += 1;
}

pub fn release(s: *Sender, control: Control) void {
    s.lock.lock();
    defer s.lock.unlock();
    const k = &s.keys[control.index()];
    k.by -= 1;
    if (k.by == 0) s.letGoOf(control);
}

/// Moves the mouse in counts, or turns its wheel in notches. Any thread.
pub fn turn(s: *Sender, axis: Ui.MouseAxis, amount: f32) Error!void {
    if (!std.math.isFinite(amount)) return error.Invalid;
    const counts = std.math.lossyCast(i32, @round(if (axis == .wheelX or axis == .wheelY) amount * notch else amount));
    const mouse: Keyboard.MOUSEINPUT = switch (axis) {
        .moveX => .{ .dx = counts, .dwFlags = .{ .MOUSEEVENTF_MOVE = true } },
        .moveY => .{ .dy = counts, .dwFlags = .{ .MOUSEEVENTF_MOVE = true } },
        .wheelX => .{ .mouseData = @bitCast(counts), .dwFlags = .{ .MOUSEEVENTF_HWHEEL = true } },
        .wheelY => .{ .mouseData = @bitCast(counts), .dwFlags = .{ .MOUSEEVENTF_WHEEL = true } },
        _ => return error.Invalid,
    };
    s.lock.lock();
    defer s.lock.unlock();
    try s.check(.mouseAxis(axis));
    if (!s.send(.{ .type = .INPUT_MOUSE, .Anonymous = .{ .mi = mouse } })) return error.NotInFront;
}

/// Lets go of all it holds once the game isn't in front, so no other program has it. Any thread.
pub fn settle(s: *Sender) void {
    if (!s.any_down.load(.acquire) or s.owner().isInFront()) return;
    s.lock.lock();
    defer s.lock.unlock();
    for (0..s.keys.len) |i| s.letGoOf(.fromIndex(i));
    s.any_down.store(false, .release);
}

fn letGoOf(s: *Sender, control: Control) void {
    const k = &s.keys[control.index()];
    if (!k.down) return;
    k.down = false;
    _ = s.send(recordOf(control, false).?);
}

fn check(s: *Sender, control: Control) Error!void {
    const o = s.owner();
    if (!o.isInFront() or !o.router.gameHas(control.device())) return error.NotInFront;
}

fn send(s: *Sender, record: Record) bool {
    if (builtin.is_test) {
        s.sent_for_tests.append(std.testing.allocator, record) catch return false;
        return true;
    }
    var one = record;
    return Keyboard.SendInput(1, &one, @sizeOf(Record)) == 1;
}

/// Null for what Windows can't be sent, like a controller's.
fn recordOf(control: Control, down: bool) ?Record {
    switch (control.value()) {
        .key => |key| {
            const scan: messages.Scan = messages.scanOf(key) orelse .{ .code = 0, .extended = false };
            const flags: Keyboard.KEYBD_EVENT_FLAGS = .{ .KEYEVENTF_EXTENDEDKEY = scan.extended, .KEYEVENTF_KEYUP = !down };
            return .{ .type = .INPUT_KEYBOARD, .Anonymous = .{ .ki = .{ .wVk = @fromBackingInt(messages.vkOf(key)), .wScan = scan.code, .dwFlags = flags } } };
        },
        .mouseButton => |b| {
            const flags: Keyboard.MOUSE_EVENT_FLAGS = switch (b) {
                .left => if (down) .{ .MOUSEEVENTF_LEFTDOWN = true } else .{ .MOUSEEVENTF_LEFTUP = true },
                .right => if (down) .{ .MOUSEEVENTF_RIGHTDOWN = true } else .{ .MOUSEEVENTF_RIGHTUP = true },
                .middle => if (down) .{ .MOUSEEVENTF_MIDDLEDOWN = true } else .{ .MOUSEEVENTF_MIDDLEUP = true },
                .x1, .x2 => if (down) .{ .MOUSEEVENTF_XDOWN = true } else .{ .MOUSEEVENTF_XUP = true },
                _ => return null,
            };
            return .{ .type = .INPUT_MOUSE, .Anonymous = .{ .mi = .{ .mouseData = if (b == .x1) 1 else if (b == .x2) 2 else 0, .dwFlags = flags } } };
        },
        else => return null,
    }
}

// Motors

/// A motor's speed, from 0 to 1.
pub fn speed(v: f32) u16 {
    return @round(std.math.clamp(if (std.math.isNan(v)) 0 else v, 0, 1) * std.math.maxInt(u16));
}

/// Runs `pad`'s motors at `v` whatever the game sets, or as it last did if null. False with no such controller.
pub fn rumble(s: *Sender, pad: usize, v: ?Vibration) bool {
    const set = xinput.findSet() orelse return false;
    s.lock.lock();
    defer s.lock.unlock();
    s.ours[pad] = v;
    var out = s.motorsOf(pad);
    input.bypass.begin();
    defer input.bypass.end();
    if (set(@intCast(pad), &out) == xinput.success) return true;
    s.ours[pad] = null;
    return false;
}

/// What `pad`'s motors are to run at. Under `lock`.
fn motorsOf(s: *const Sender, pad: usize) Vibration {
    return if (s.is_still) .{} else s.ours[pad] orelse s.game[pad];
}

/// Stops them all, or runs them as they were last set. Any thread.
pub fn stopMotors(s: *Sender, on: bool) void {
    s.lock.lock();
    defer s.lock.unlock();
    if (s.is_still == on) return;
    s.is_still = on;
    const set = xinput.findSet() orelse return;
    input.bypass.begin();
    defer input.bypass.end();
    for (0..xinput.slots) |pad| {
        var out = s.motorsOf(pad);
        _ = set(@intCast(pad), &out);
    }
}

/// What the game sets, passed on unless we have that one or they're stopped.
pub fn gameSets(s: *Sender, original: SetState, user: u32, v: *Vibration) u32 {
    if (input.bypass.active() or user >= s.game.len) return original(user, v);
    s.lock.lock();
    defer s.lock.unlock();
    s.game[user] = v.*;
    var out = s.motorsOf(user);
    // `xinput9_1_0`'s calls another we hook, which isn't to wait for this lock
    input.bypass.begin();
    defer input.bypass.end();
    return original(user, &out);
}
