//! GameInput (v0): reads pads when there's no XInput, and hides readings from the game as it gets them.

const GameInput = @This();

const std = @import("std");
const os = @import("lib_os");
const hook = @import("host_hook");
const input = @import("root.zig");
const messages = @import("messages.zig");
const Gaming = @import("GamingInput.zig");
const Pads = @import("Pads.zig");

const W = input.W;
const Ui = @import("wraith_ui").Wraith.Ui;
const com = os.com;
const Atomic = os.atomic.Value;
const Router = input.Router;
const Pad = Pads.Pad;
const Method = hook.Method;
const Motors = @import("Motors.zig").Motors;
const HRESULT = os.sys.Win32.Foundation.HRESULT;
const G = os.sys.Win32.UI.Input.GameInput;
const log = std.log.scoped(.input);

pub const dll = "gameinput.dll";

/// Its buttons are Windows.Gaming.Input's.
fn readingOf(s: G.GameInputGamepadState) Gaming.Reading {
    return .{
        .Buttons = @bitCast(s.buttons),
        .LeftTrigger = s.leftTrigger,
        .RightTrigger = s.rightTrigger,
        .LeftThumbstickX = s.leftThumbstickX,
        .LeftThumbstickY = s.leftThumbstickY,
        .RightThumbstickX = s.rightThumbstickX,
        .RightThumbstickY = s.rightThumbstickY,
    };
}

fn stateOf(r: Gaming.Reading) G.GameInputGamepadState {
    return .{
        .buttons = @bitCast(r.Buttons),
        .leftTrigger = @floatCast(r.LeftTrigger),
        .rightTrigger = @floatCast(r.RightTrigger),
        .leftThumbstickX = @floatCast(r.LeftThumbstickX),
        .leftThumbstickY = @floatCast(r.LeftThumbstickY),
        .rightThumbstickX = @floatCast(r.RightThumbstickX),
        .rightThumbstickY = @floatCast(r.RightThumbstickY),
    };
}

fn make() ?*G.IGameInput {
    const f = G.GameInputCreate_find() orelse return null;
    var gi: *G.IGameInput = undefined;
    return if (com.ok(f(&gi))) gi else null;
}

// The source

const SourceState = struct {
    allocator: std.mem.Allocator,
    gi: *G.IGameInput,

    /// Pads seen, by slot, with a ref.
    devices: [input.max_pads]?*G.IGameInputDevice = @splat(null),

    const gamepad: G.GameInputKind = .{ .GameInputKindGamepad = true };

    fn read(ctx: *anyopaque, out: *[input.max_pads]?Pad) void {
        const self: *SourceState = @ptrCast(@alignCast(ctx));
        // The latest from any pad, to learn of new ones
        var latest: *G.IGameInputReading = undefined;
        if (com.ok(self.gi.GetCurrentReading(gamepad, null, &latest))) {
            defer _ = latest.Release();
            // Null once it's unplugged
            var device: ?*G.IGameInputDevice = null;
            latest.GetDevice(@ptrCast(&device));
            if (device) |d| self.learn(d);
        }
        for (self.devices, out) |device, *o| {
            const d = device orelse continue;
            var reading: *G.IGameInputReading = undefined;
            if (!com.ok(self.gi.GetCurrentReading(gamepad, d, &reading))) continue;
            defer _ = reading.Release();
            var state: G.GameInputGamepadState = .{};
            if (reading.GetGamepadState(&state)) o.* = Gaming.padOf(readingOf(state));
        }
    }

    /// Keeps a reference to `device` if it's new and there's space.
    fn learn(self: *SourceState, device: *G.IGameInputDevice) void {
        const known = std.mem.indexOfScalar(?*G.IGameInputDevice, &self.devices, device) != null;
        if (!known) if (std.mem.indexOfScalar(?*G.IGameInputDevice, &self.devices, null)) |free| {
            self.devices[free] = device;
            return;
        };
        _ = device.Release();
    }

    fn deinit(ctx: *anyopaque) void {
        const self: *SourceState = @ptrCast(@alignCast(ctx));
        for (self.devices) |d| if (d) |device| {
            _ = device.Release();
        };
        _ = self.gi.Release();
        self.allocator.destroy(self);
    }
};

/// Fails without GameInput.
pub fn source(allocator: std.mem.Allocator) !Pads.Source {
    const gi = make() orelse return error.NoGameInput;
    errdefer _ = gi.Release();
    const self = try allocator.create(SourceState);
    self.* = .{ .allocator = allocator, .gi = gi };
    return .{ .ctx = self, .read = SourceState.read, .deinit = SourceState.deinit, .which = .gameInput };
}

// The gate

const Current = Method(getCurrentReading);
const Next = Method(getNextReading);
const Keys = Method(getKeyState);
const Mice = Method(getMouseState);
const Gamepads = Method(getGamepadState);
const Rumbles = Method(setRumbleState);

fn rumble(device: *G.IGameInputDevice, v: G.GameInputRumbleParams) void {
    var out = v;
    device.SetRumbleState(&out);
}

/// `GetKeyState`'s array may be null, to count them.
const GetKeyState = *const fn (reading: *G.IGameInputReading, max: u32, out: ?[*]G.GameInputKeyState) callconv(.winapi) u32;

router: *const Router,

/// Held to add to a reading's methods and its device's, as readings turn up.
lock: os.sync.Mutex = .{},

motors: Motors(G.IGameInputDevice, G.GameInputRumbleParams, rumble),

/// The last mouse state the game saw, which it keeps seeing while its mouse is taken.
mouse_seen: [4]Atomic(i64) = @splat(.init(0)),

/// Hooks where the game gets readings. Once the DLL's loaded.
pub fn create(allocator: std.mem.Allocator, router: *const Router) !*GameInput {
    const gi = make() orelse return error.NoGameInput;
    defer _ = gi.Release();
    const self = try allocator.create(GameInput);
    errdefer allocator.destroy(self);
    self.* = .{ .router = router, .motors = .{ .a = allocator } };
    errdefer _ = unhook(self);
    _ = try Current.add(self, @intFromPtr(gi.vtbl.GetCurrentReading), input.hooking);
    _ = try Next.add(self, @intFromPtr(gi.vtbl.GetNextReading), input.hooking);
    _ = try Next.add(self, @intFromPtr(gi.vtbl.GetPreviousReading), input.hooking);
    return self;
}

/// Unhooks, waiting for calls in flight. False if one never left, and then it's left there.
pub fn destroy(self: *GameInput, allocator: std.mem.Allocator) bool {
    if (!self.unhook()) return false;
    self.motors.deinit();
    allocator.destroy(self);
    return true;
}

fn unhook(self: *GameInput) bool {
    // First what adds to the rest
    const current = Current.remove();
    const next = Next.remove();
    self.lock.lock();
    defer self.lock.unlock();
    const keys = Keys.remove();
    const mice = Mice.remove();
    const pads = Gamepads.remove();
    const rumbles = Rumbles.remove();
    return current and next and keys and mice and pads and rumbles;
}

fn getCurrentReading(self: *GameInput, original: @FieldType(G.IGameInput.VTable, "GetCurrentReading"), gi: *G.IGameInput, kind: G.GameInputKind, device: ?*G.IGameInputDevice, out: **G.IGameInputReading) HRESULT {
    const result = original(gi, kind, device, out);
    if (com.ok(result)) self.learn(out.*);
    return result;
}

fn getNextReading(self: *GameInput, original: @FieldType(G.IGameInput.VTable, "GetNextReading"), gi: *G.IGameInput, reference: *G.IGameInputReading, kind: G.GameInputKind, device: ?*G.IGameInputDevice, out: **G.IGameInputReading) HRESULT {
    const result = original(gi, reference, kind, device, out);
    if (com.ok(result)) self.learn(out.*);
    return result;
}

/// Hooks a reading's methods and its device's, if they're new.
fn learn(self: *GameInput, reading: *G.IGameInputReading) void {
    const keys = @intFromPtr(reading.vtbl.GetKeyState);
    const mouse = @intFromPtr(reading.vtbl.GetMouseState);
    const pad = @intFromPtr(reading.vtbl.GetGamepadState);
    var device: *G.IGameInputDevice = undefined;
    reading.GetDevice(&device);
    defer _ = device.Release();
    const motors = @intFromPtr(device.vtbl.SetRumbleState);
    self.lock.lock();
    defer self.lock.unlock();
    if (Keys.covers(keys) and Mice.covers(mouse) and Gamepads.covers(pad) and Rumbles.covers(motors)) return;
    _ = Keys.add(self, keys, input.hooking) catch |err| log.warn("can't hide GameInput's keys from the game: {t}", .{err});
    _ = Mice.add(self, mouse, input.hooking) catch |err| log.warn("can't hide GameInput's mouse from the game: {t}", .{err});
    _ = Gamepads.add(self, pad, input.hooking) catch |err| log.warn("can't hide GameInput's gamepads from the game: {t}", .{err});
    _ = Rumbles.add(self, motors, input.hooking) catch |err| log.warn("can't stop GameInput's vibration: {t}", .{err});
}

fn keyOf(k: G.GameInputKeyState) ?Ui.Key {
    const extended: isize = if (k.scanCode & 0xFF00 == 0xE000) 1 << 24 else 0;
    return messages.keyOf(k.virtualKey, (@as(isize, @intCast(k.scanCode & 0xFF)) << 16) | extended);
}

/// Held keys the game doesn't own aren't in the list.
fn getKeyState(self: *GameInput, original: GetKeyState, reading: *G.IGameInputReading, max: u32, out: ?[*]G.GameInputKeyState) u32 {
    const count = original(reading, max, out);
    const keys = out orelse return count;
    if (input.bypass.active()) return count;
    var left: u32 = 0;
    for (keys[0..@min(count, max)]) |k| {
        const hidden = if (keyOf(k)) |key| !self.router.gameSees(.key(key)) else !self.router.gameHas(.keyboard);
        if (hidden) continue;
        keys[left] = k;
        left += 1;
    }
    return left;
}

fn getMouseState(self: *GameInput, original: @FieldType(G.IGameInputReading.VTable, "GetMouseState"), reading: *G.IGameInputReading, out: *G.GameInputMouseState) bool {
    if (!original(reading, out)) return false;
    if (input.bypass.active()) return true;
    var buttons: u32 = @bitCast(out.buttons);
    for (input.members(Ui.MouseButton)) |b| {
        if (buttons & input.bitOf(b) != 0 and !self.router.gameSees(.mouseButton(b))) buttons &= ~@as(u32, input.bitOf(b));
    }
    out.buttons = @bitCast(buttons);
    const fields = [_]*i64{ &out.positionX, &out.positionY, &out.wheelX, &out.wheelY };
    const has = self.router.gameHas(.mouse);
    for (fields, &self.mouse_seen) |f, *seen| {
        if (has) seen.store(f.*, .release) else f.* = seen.load(.acquire);
    }
    return true;
}

fn getGamepadState(self: *GameInput, original: @FieldType(G.IGameInputReading.VTable, "GetGamepadState"), reading: *G.IGameInputReading, out: *G.GameInputGamepadState) bool {
    if (!original(reading, out)) return false;
    if (input.bypass.active()) return true;
    var r = readingOf(out.*);
    Gaming.strip(&r, Gaming.hiddenOf(self.router), !self.router.gameHas(.pad));
    out.* = stateOf(r);
    return true;
}

fn setRumbleState(self: *GameInput, original: @FieldType(G.IGameInputDevice.VTable, "SetRumbleState"), device: *G.IGameInputDevice, params: ?*G.GameInputRumbleParams) void {
    if (input.bypass.active()) return original(device, params);
    self.motors.lock.lock();
    defer self.motors.lock.unlock();
    var out = self.motors.heard(device, if (params) |p| p.* else .{});
    // It can go on through XInput, which we hook too
    input.bypass.begin();
    defer input.bypass.end();
    original(device, &out);
}

const tests = struct {
    const testing = std.testing;

    test "keys by scan code" {
        try testing.expectEqual(.rightCtrl, keyOf(.{ .scanCode = 0xE01D, .virtualKey = 0x11 }).?);
        try testing.expectEqual(.keypadEnter, keyOf(.{ .scanCode = 0xE01C, .virtualKey = 0x0D }).?);
        try testing.expectEqual(.a, keyOf(.{ .scanCode = 0x1E, .codePoint = 'a', .virtualKey = 'A' }).?);
    }

    test "the game's readings are hooked, where there's GameInput" {
        defer testing.expect(hook.deinit()) catch @panic("a call never left a hook");
        var router: Router = .for_tests;
        const self = create(testing.allocator, &router) catch return error.SkipZigTest;
        defer testing.expect(self.destroy(testing.allocator)) catch @panic("a call never left a hook");
        try testing.expectEqual(1, Current.count());
    }
};

test {
    _ = tests;
}
