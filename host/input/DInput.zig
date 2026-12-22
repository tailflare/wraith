//! Hides DirectInput 8's keyboard and mouse from the game. Finds the methods on probe devices. Custom mouse formats are hidden whole while any button is.

const DInput = @This();

const std = @import("std");
const os = @import("lib_os");
const hook = @import("host_hook");
const input = @import("root.zig");
const messages = @import("messages.zig");

const W = input.W;
const Ui = @import("wraith_ui").Wraith.Ui;
const com = os.com;
const Router = input.Router;
const Control = input.Control;
const Method = hook.Method;
const HRESULT = os.sys.Win32.Foundation.HRESULT;
const D = os.sys.Win32.Devices.HumanInterfaceDevice;
const Keyboard = os.sys.Win32.UI.Input.KeyboardAndMouse;

pub const dll = "dinput8.dll";

const State = Method(getDeviceState);
const Data = Method(getDeviceData);

const Device = D.IDirectInputDevice8W;
const GetDeviceState = *const fn (device: *Device, size: u32, data: ?*anyopaque) callconv(.winapi) HRESULT;
const GetDeviceData = *const fn (device: *Device, object_size: u32, data: ?[*]u8, count: *u32, flags: u32) callconv(.winapi) HRESULT;

pub const Kind = enum { mouse, keyboard, other };

fn kindOf(device: *Device) Kind {
    var caps: D.DIDEVCAPS = .{ .dwSize = @sizeOf(D.DIDEVCAPS) };
    if (!com.ok(device.GetCapabilities(&caps))) return .other;
    return switch (caps.dwDevType & 0xFF) {
        D.DI8DEVTYPE_MOUSE, D.DIDEVTYPE_MOUSE => .mouse,
        D.DI8DEVTYPE_KEYBOARD, D.DIDEVTYPE_KEYBOARD => .keyboard,
        else => .other,
    };
}

/// A DIK code's key: its scan code, with 0x80 for E0.
pub fn keyOfDik(dik: u8) ?Ui.Key {
    const scan: u32 = (dik & 0x7F) | (if (dik & 0x80 != 0) @as(u32, 0xE000) else 0);
    const vk = Keyboard.MapVirtualKeyW(scan, .MAPVK_VSC_TO_VK_EX);
    if (vk == 0 or vk > 255) return null;
    const extended: isize = if (dik & 0x80 != 0) 1 << 24 else 0;
    return messages.keyOf(vk, (@as(isize, dik & 0x7F) << 16) | extended);
}

pub fn dikOfKey(key: Ui.Key) ?u8 {
    const scan = messages.scanOf(key) orelse return null;
    return (scan.code & 0x7F) | (if (scan.extended) @as(u8, 0x80) else 0);
}

/// Windows' system mouse or keyboard, through either interface.
const Probe = struct {
    di: *D.IDirectInput8W,
    device: *Device,

    fn open(interface: *const @TypeOf(D.IDirectInput8W.IID), which: *const @TypeOf(D.GUID_SysMouse)) !Probe {
        const Create = *const fn (instance: usize, version: u32, iid: *const anyopaque, out: **D.IDirectInput8W, outer: ?*anyopaque) callconv(.winapi) HRESULT;
        const CreateDevice = *const fn (di: *D.IDirectInput8W, which: *const anyopaque, out: **Device, outer: ?*anyopaque) callconv(.winapi) HRESULT;
        const create_di: Create = @ptrFromInt(os.module.findExport(try os.module.systemBase(dll), "DirectInput8Create") orelse return error.MissingExport);
        var p: Probe = undefined;
        if (!com.ok(create_di(os.module.mainBase(), D.DIRECTINPUT_VERSION, interface, &p.di, null))) return error.CreateDirectInputFailed;
        errdefer _ = p.di.Release();
        const create_device: CreateDevice = @ptrCast(p.di.vtbl.CreateDevice);
        if (!com.ok(create_device(p.di, which, &p.device, null))) return error.CreateDeviceFailed;
        return p;
    }

    fn close(p: Probe) void {
        _ = p.device.Release();
        _ = p.di.Release();
    }
};

/// What the game was told is held: mouse buttons by `DIMOFS_BUTTON` index, keys by DIK code.
pub const Held = struct {
    buttons: std.StaticBitSet(8) = .empty,
    keys: std.StaticBitSet(256) = .empty,

    fn take(self: *Held, control: Control, into: *Held) void {
        if (control.asMouseButton()) |b| {
            const i: usize = @intCast(@backingInt(b));
            if (self.buttons.isSet(i)) into.buttons.set(i);
            self.buttons.unset(i);
        }
        if (control.asKey()) |k| if (dikOfKey(k)) |dik| {
            if (self.keys.isSet(dik)) into.keys.set(dik);
            self.keys.unset(dik);
        };
    }
};

router: *const Router,

/// Guards the rest.
lock: os.sync.Mutex = .{},
held: Held = .{},

/// Releases for its next `GetDeviceData`.
pending: Held = .{},

/// Once the DLL's loaded.
pub fn create(allocator: std.mem.Allocator, router: *const Router) !*DInput {
    const self = try allocator.create(DInput);
    errdefer allocator.destroy(self);
    self.* = .{ .router = router };
    errdefer _ = unhook();
    for ([_]*const @TypeOf(D.IDirectInput8W.IID){ &D.IDirectInput8A.IID, &D.IDirectInput8W.IID }) |interface| {
        for ([_]*const @TypeOf(D.GUID_SysMouse){ &D.GUID_SysMouse, &D.GUID_SysKeyboard }) |which| {
            const probe = Probe.open(interface, which) catch continue;
            defer probe.close();
            _ = try State.add(self, @intFromPtr(probe.device.vtbl.GetDeviceState), input.hooking);
            _ = try Data.add(self, @intFromPtr(probe.device.vtbl.GetDeviceData), input.hooking);
        }
    }
    if (State.count() == 0) return error.CreateDeviceFailed;
    return self;
}

/// Unhooks, waiting for calls in flight. False if one never left, and then it's left there.
pub fn destroy(self: *DInput, allocator: std.mem.Allocator) bool {
    if (!unhook()) return false;
    allocator.destroy(self);
    return true;
}

fn unhook() bool {
    const state = State.remove();
    return Data.remove() and state;
}

/// The game's told `control`'s up on its next buffered read, if it thought it held.
pub fn release(self: *DInput, control: Control) void {
    self.lock.lock();
    defer self.lock.unlock();
    self.held.take(control, &self.pending);
}

/// What to hide, checked on every read.
pub const Gate = struct {
    router: *const Router,

    fn key(g: Gate, dik: u8, down: bool) bool {
        if (input.bypass.active()) return false;
        const k = keyOfDik(dik) orelse return !g.router.gameHas(.keyboard);
        return !g.sees(.key(k), down);
    }

    /// By `DIMOFS_BUTTON` index. The first five are ours, in the same order.
    fn button(g: Gate, index: usize, down: bool) bool {
        if (input.bypass.active()) return false;
        if (index >= 5) return !g.router.gameHas(.mouse);
        return !g.sees(.mouseButton(@fromBackingInt(@intCast(index))), down);
    }

    fn mouse(g: Gate) bool {
        return !input.bypass.active() and !g.router.gameHas(.mouse);
    }

    /// A press goes by who'd get it, a release by who had it.
    fn sees(g: Gate, control: Control, down: bool) bool {
        return if (down) g.router.gameSees(control) else g.router.gameHad(control);
    }
};

// Hooks

fn getDeviceState(self: *DInput, original: GetDeviceState, device: *Device, size: u32, data: ?*anyopaque) HRESULT {
    const result = original(device, size, data);
    if (!com.ok(result)) return result;
    const out = data orelse return result;
    stripState(kindOf(device), @as([*]u8, @ptrCast(out))[0..size], .{ .router = self.router });
    return result;
}

fn getDeviceData(self: *DInput, original: GetDeviceData, device: *Device, object_size: u32, data: ?[*]u8, count: *u32, flags: u32) HRESULT {
    const capacity = count.*;
    const result = original(device, object_size, data, count, flags);
    if (!com.ok(result) or object_size < event_size) return result;
    const buffer = data orelse return result;
    const kind = kindOf(device);
    if (kind == .other) return result;

    const events = buffer[0 .. @as(usize, capacity) * object_size];
    var left = filterEvents(kind, events, object_size, count.*, .{ .router = self.router });

    self.lock.lock();
    defer self.lock.unlock();
    for (0..left) |i| observe(&self.held, kind, events[i * object_size ..][0..event_size]);
    if (flags & D.DIGDD_PEEK == 0) left = appendReleases(&self.pending, kind, events, object_size, left, capacity);
    count.* = left;
    return result;
}

// On the game's buffers

/// X, Y and the wheel as i32s, then 4 or 8 buttons.
const mouse_wheel = 8;
const mouse_buttons = 12;

pub fn stripState(kind: Kind, state: []u8, gate: Gate) void {
    switch (kind) {
        .mouse => {
            const standard = state.len == 16 or state.len == 20;
            if (!standard) {
                if (gate.mouse()) @memset(state, 0);
                return;
            }
            if (gate.mouse()) @memset(state[0..mouse_buttons], 0);
            for (state[mouse_buttons..], 0..) |*b, i| {
                if (b.* & 0x80 != 0 and gate.button(i, true)) b.* = 0;
            }
        },
        .keyboard => {
            if (state.len != 256) {
                if (!gate.router.gameHas(.keyboard) and !input.bypass.active()) @memset(state, 0);
                return;
            }
            for (state, 0..) |*key, dik| {
                if (key.* != 0 and gate.key(@intCast(dik), true)) key.* = 0;
            }
        },
        .other => {},
    }
}

/// Offset, data, time stamp and sequence. `uAppData` may follow.
const event_size = 16;

fn eventField(event: []const u8, index: usize) u32 {
    return std.mem.readInt(u32, event[index * 4 ..][0..4], .little);
}

fn hidesEvent(kind: Kind, event: []const u8, gate: Gate) bool {
    const offset = eventField(event, 0);
    const down = eventField(event, 1) & 0x80 != 0;
    return switch (kind) {
        .mouse => if (offset < mouse_buttons) gate.mouse() else gate.button(offset - mouse_buttons, down),
        .keyboard => offset < 256 and gate.key(@intCast(offset), down),
        .other => false,
    };
}

/// Keeps the rest in order. How many are left.
pub fn filterEvents(kind: Kind, events: []u8, object_size: u32, count: u32, gate: Gate) u32 {
    var left: u32 = 0;
    for (0..count) |i| {
        const event = events[i * object_size ..][0..object_size];
        if (hidesEvent(kind, event, gate)) continue;
        if (left != i) @memmove(events[left * object_size ..][0..object_size], event);
        left += 1;
    }
    return left;
}

fn observe(held: *Held, kind: Kind, event: []const u8) void {
    const offset = eventField(event, 0);
    const down = eventField(event, 1) & 0x80 != 0;
    switch (kind) {
        .mouse => if (offset >= mouse_buttons and offset < mouse_buttons + 8) held.buttons.setValue(offset - mouse_buttons, down),
        .keyboard => if (offset < 256) held.keys.setValue(offset, down),
        .other => {},
    }
}

/// Adds up events for `pending` as room allows. The new count.
pub fn appendReleases(pending: *Held, kind: Kind, events: []u8, object_size: u32, count: u32, capacity: u32) u32 {
    var n = count;
    const sequence = if (count != 0) eventField(events[(count - 1) * object_size ..], 3) else 0;
    const time: u32 = @truncate(os.time.ticks());
    switch (kind) {
        .mouse => while (n < capacity) {
            const b = pending.buttons.toggleFirstSet() orelse break;
            writeEvent(events[n * object_size ..][0..object_size], @intCast(mouse_buttons + b), time, sequence);
            n += 1;
        },
        .keyboard => while (n < capacity) {
            const key = pending.keys.toggleFirstSet() orelse break;
            writeEvent(events[n * object_size ..][0..object_size], @intCast(key), time, sequence);
            n += 1;
        },
        .other => {},
    }
    return n;
}

fn writeEvent(event: []u8, offset: u32, time: u32, sequence: u32) void {
    @memset(event, 0);
    std.mem.writeInt(u32, event[0..4], offset, .little);
    std.mem.writeInt(u32, event[8..12], time, .little);
    std.mem.writeInt(u32, event[12..16], sequence, .little);
}

const tests = struct {
    const testing = std.testing;

    fn event(buf: []u8, offset: u32, data: u32, sequence: u32) void {
        @memset(buf, 0);
        std.mem.writeInt(u32, buf[0..4], offset, .little);
        std.mem.writeInt(u32, buf[4..8], data, .little);
        std.mem.writeInt(u32, buf[12..16], sequence, .little);
    }

    test "DIK codes and keys" {
        try testing.expectEqual(Ui.Key.a, keyOfDik(0x1E).?);
        try testing.expectEqual(Ui.Key.rightCtrl, keyOfDik(0x9D).?);
        try testing.expectEqual(Ui.Key.keypadEnter, keyOfDik(0x9C).?);
        try testing.expectEqual(0x1E, dikOfKey(.a).?);
        try testing.expectEqual(0x9D, dikOfKey(.rightCtrl).?);
        try testing.expectEqual(0x9C, dikOfKey(.keypadEnter).?);
        try testing.expectEqual(0x1C, dikOfKey(.enter).?);
        try testing.expectEqual(0xCB, dikOfKey(.left).?);
        try testing.expectEqual(0x4B, dikOfKey(.keypad4).?);
        try testing.expectEqual(0xB7, dikOfKey(.printScreen).?);
    }

    test "mouse state, by part" {
        var r: Router = .for_tests;
        const full: [20]u8 = @splat(0x80);
        var state = full;
        stripState(.mouse, &state, .{ .router = &r });
        try testing.expectEqualSlices(u8, &full, &state);
        _ = r.press(.{}, .mouseButton(.right), true, false);
        r.capture(.keyboard, 1);
        r.capture(.mouse, 1);
        // Nobody holds the right button now, and the rest would go to the capture
        stripState(.mouse, &state, .{ .router = &r });
        try testing.expectEqualSlices(u8, &@as([20]u8, @splat(0)), &state);
        r.capture(.mouse, Router.game);
        state = full;
        stripState(.mouse, &state, .{ .router = &r });
        try testing.expectEqualSlices(u8, full[0..12], state[0..12]);
        try testing.expectEqual(0x80, state[12]);
        try testing.expectEqual(0, state[13]);
    }

    test "keyboard state, by key" {
        var r: Router = .for_tests;
        r.capture(.keyboard, 1);
        var state: [256]u8 = @splat(0x80);
        stripState(.keyboard, &state, .{ .router = &r });
        try testing.expectEqualSlices(u8, &@as([256]u8, @splat(0)), &state);
        r.capture(.keyboard, Router.game);
        _ = r.press(.{}, .key(.leftCtrl), true, false);
        r.capture(.keyboard, 1);
        r.capture(.keyboard, Router.game);
        state = @splat(0x80);
        stripState(.keyboard, &state, .{ .router = &r });
        try testing.expectEqual(0, state[0x1D]);
        try testing.expectEqual(0x80, state[0x1E]);
        input.bypass.begin();
        defer input.bypass.end();
        r.capture(.keyboard, 1);
        state = @splat(0x80);
        stripState(.keyboard, &state, .{ .router = &r });
        try testing.expectEqual(0x80, state[0x1D]);
    }

    test "buffered reads filtered, and releases added" {
        var r: Router = .for_tests;
        const size = 24; // with uAppData, as on x64
        var events: [4 * size]u8 = undefined;
        event(events[0..size], 0, 5, 1); // X
        event(events[size..][0..size], mouse_buttons, 0x80, 2); // left down
        event(events[2 * size ..][0..size], mouse_wheel, 120, 3); // wheel

        var held: Held = .{};
        try testing.expectEqual(3, filterEvents(.mouse, &events, size, 3, .{ .router = &r }));
        for (0..3) |i| observe(&held, .mouse, events[i * size ..][0..size]);
        try testing.expect(held.buttons.isSet(0));

        r.capture(.mouse, 1);
        const left = filterEvents(.mouse, &events, size, 3, .{ .router = &r });
        try testing.expectEqual(0, left);
        var pending: Held = .{};
        held.take(.mouseButton(.left), &pending);
        try testing.expectEqual(1, appendReleases(&pending, .mouse, &events, size, left, 4));
        try testing.expectEqual(mouse_buttons, eventField(events[0..size], 0));
        try testing.expectEqual(0, eventField(events[0..size], 1));
        try testing.expectEqual(0, pending.buttons.count());
    }

    test "the system devices are covered" {
        defer testing.expect(hook.deinit()) catch @panic("a call never left a hook");
        var r: Router = .for_tests;
        const self = try create(testing.allocator, &r);
        defer testing.expect(self.destroy(testing.allocator)) catch @panic("a call never left a hook");
        const probe: Probe = try .open(&D.IDirectInput8W.IID, &D.GUID_SysKeyboard);
        defer probe.close();
        try testing.expect(State.covers(@intFromPtr(probe.device.vtbl.GetDeviceState)) and Data.covers(@intFromPtr(probe.device.vtbl.GetDeviceData)));
        try testing.expectEqual(Kind.keyboard, kindOf(probe.device));
    }
};

test {
    _ = tests;
}
