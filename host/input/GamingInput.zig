//! Windows.Gaming.Input. Reads pads without XInput, and hides input from the game. Hooks each pad as it appears.

const Gaming = @This();

const std = @import("std");
const os = @import("lib_os");
const hook = @import("host_hook");
const input = @import("root.zig");
const Pads = @import("Pads.zig");

const W = input.W;
const Ui = @import("wraith_ui").Wraith.Ui;
const com = os.com;
const Router = input.Router;
const Pad = Pads.Pad;
const Method = hook.Method;
const Motors = @import("Motors.zig").Motors;
const HRESULT = os.sys.Win32.Foundation.HRESULT;
const WinRT = os.sys.Win32.System.WinRT;
const G = os.sys.Win32.UI.Input.GamingInput;
const log = std.log.scoped(.input);

pub const dll = "windows.gaming.input.dll";
pub const Reading = G.GamepadReading;

const trigger_threshold = 0.12;

/// Triggers are analog, and there's no guide button.
fn maskOf(b: Ui.PadButton) u32 {
    const flags: G.GamepadButtons = switch (b) {
        .a => .{ .A = true },
        .b => .{ .B = true },
        .x => .{ .X = true },
        .y => .{ .Y = true },
        .leftShoulder => .{ .LeftShoulder = true },
        .rightShoulder => .{ .RightShoulder = true },
        .dpadUp => .{ .DPadUp = true },
        .dpadDown => .{ .DPadDown = true },
        .dpadLeft => .{ .DPadLeft = true },
        .dpadRight => .{ .DPadRight = true },
        .start => .{ .Menu = true },
        .back => .{ .View = true },
        .leftStick => .{ .LeftThumbstick = true },
        .rightStick => .{ .RightThumbstick = true },
        else => .{},
    };
    return @bitCast(flags);
}

pub fn padOf(r: Reading) Pad {
    const buttons: u32 = @bitCast(r.Buttons);
    var p: Pad = .{
        .leftX = @floatCast(r.LeftThumbstickX),
        .leftY = @floatCast(r.LeftThumbstickY),
        .rightX = @floatCast(r.RightThumbstickX),
        .rightY = @floatCast(r.RightThumbstickY),
        .leftTrigger = @floatCast(r.LeftTrigger),
        .rightTrigger = @floatCast(r.RightTrigger),
    };
    for (input.members(Ui.PadButton)) |b| {
        if (buttons & maskOf(b) != 0) p.buttons |= input.padBitOf(b);
    }
    if (r.LeftTrigger > trigger_threshold) p.buttons |= input.padBitOf(.leftTrigger);
    if (r.RightTrigger > trigger_threshold) p.buttons |= input.padBitOf(.rightTrigger);
    return p;
}

/// Hidden buttons read as up, and axes as at rest. `buttons` has a bit per `PadButton`.
pub fn strip(r: *Reading, buttons: u32, axes: bool) void {
    var mask: u32 = 0;
    for (input.members(Ui.PadButton)) |b| {
        if (buttons & input.padBitOf(b) != 0) mask |= maskOf(b);
    }
    r.Buttons = @bitCast(@as(u32, @bitCast(r.Buttons)) & ~mask);
    if (axes) r.* = .{ .Timestamp = r.Timestamp, .Buttons = r.Buttons };
    if (buttons & input.padBitOf(.leftTrigger) != 0) r.LeftTrigger = 0;
    if (buttons & input.padBitOf(.rightTrigger) != 0) r.RightTrigger = 0;
}

/// Pads can't be told apart here, so a capture hides them on all.
pub fn hiddenOf(router: *const Router) u32 {
    var hidden: u32 = 0;
    for (input.members(Ui.PadButton)) |b| {
        for (0..input.max_pads) |slot| {
            if (!router.gameSees(.padButton(slot, b))) hidden |= input.padBitOf(b);
        }
    }
    return hidden;
}

/// With a reference. Needs WinRT initialized on this thread.
fn statics() ?*G.IGamepadStatics {
    const name = G.Gamepad;
    var header: WinRT.HSTRING_HEADER = .{};
    var string: WinRT.HSTRING = undefined;
    const reference = WinRT.WindowsCreateStringReference_find() orelse return null;
    if (!com.ok(reference(name, @intCast(std.mem.len(name)), &header, &string))) return null;
    var out: *anyopaque = undefined;
    if (!com.ok(WinRT.RoGetActivationFactory(string, @constCast(&G.IGamepadStatics.IID), &out))) return null;
    return @ptrCast(@alignCast(out));
}

/// True if it needs `RoUninitialize`.
fn initialize() bool {
    const init = WinRT.RoInitialize_find() orelse return false;
    return com.ok(init(.RO_INIT_MULTITHREADED));
}

/// Connected gamepads with references, then nulls.
fn gamepads(s: *G.IGamepadStatics) [input.max_pads]?*G.IGamepad {
    var out: [input.max_pads]?*G.IGamepad = @splat(null);
    var list: *G.IVectorView_Gamepad = undefined;
    if (!com.ok(s.get_Gamepads(&list))) return out;
    defer _ = list.Release();
    fill(list, &out);
    return out;
}

fn fill(list: *G.IVectorView_Gamepad, out: []?*G.IGamepad) void {
    var size: u32 = 0;
    if (!com.ok(list.get_Size(&size))) return;
    for (out[0..@min(size, out.len)], 0..) |*o, i| {
        var pad: *G.IGamepad = undefined;
        if (com.ok(list.GetAt(@intCast(i), &pad))) o.* = pad;
    }
}

const SourceState = struct {
    allocator: std.mem.Allocator,
    statics: ?*G.IGamepadStatics = null,
    tried: bool = false,

    fn read(ctx: *anyopaque, out: *[input.max_pads]?Pad) void {
        const self: *SourceState = @ptrCast(@alignCast(ctx));
        // WinRT has to be initialized on this thread. Its exit undoes it
        if (!self.tried) {
            self.tried = true;
            _ = initialize();
            self.statics = statics();
        }
        const s = self.statics orelse return;
        for (gamepads(s), out) |pad, *o| {
            const p = pad orelse continue;
            defer _ = p.Release();
            var r: Reading = .{};
            if (com.ok(p.GetCurrentReading(&r))) o.* = padOf(r);
        }
    }

    fn deinit(ctx: *anyopaque) void {
        const self: *SourceState = @ptrCast(@alignCast(ctx));
        if (self.statics) |s| _ = s.Release();
        self.allocator.destroy(self);
    }
};

pub fn source(allocator: std.mem.Allocator) !Pads.Source {
    _ = os.module.systemBase(dll) catch return error.NoGamingInput;
    const self = try allocator.create(SourceState);
    self.* = .{ .allocator = allocator };
    return .{ .ctx = self, .read = SourceState.read, .deinit = SourceState.deinit, .which = .gamingInput };
}

const Lists = Method(getGamepads);
const Readings = Method(getCurrentReading);
const Vibrations = Method(putVibration);

fn vibrate(pad: *G.IGamepad, v: G.GamepadVibration) void {
    _ = pad.put_Vibration(v);
}

router: *const Router,

/// Held while adding gamepads.
lock: os.sync.Mutex = .{},

motors: Motors(G.IGamepad, G.GamepadVibration, vibrate),

/// Call once the DLL is loaded.
pub fn create(allocator: std.mem.Allocator, router: *const Router) !*Gaming {
    const initialized = initialize();
    defer if (initialized) WinRT.RoUninitialize();
    const s = statics() orelse return error.NoGamingInput;
    defer _ = s.Release();
    const self = try allocator.create(Gaming);
    errdefer allocator.destroy(self);
    self.* = .{ .router = router, .motors = .{ .a = allocator } };
    _ = try Lists.add(self, @intFromPtr(s.vtbl.get_Gamepads), input.hooking);
    // The game may already have its list
    self.learn(gamepads(s));
    return self;
}

/// Waits for running calls. False if one never finished, and nothing is freed.
pub fn destroy(self: *Gaming, allocator: std.mem.Allocator) bool {
    const lists = Lists.remove();
    self.lock.lock();
    const readings = Readings.remove();
    const vibrations = Vibrations.remove();
    self.lock.unlock();
    if (!lists or !readings or !vibrations) return false;
    self.motors.deinit();
    allocator.destroy(self);
    return true;
}

fn learn(self: *Gaming, pads: [input.max_pads]?*G.IGamepad) void {
    self.lock.lock();
    defer self.lock.unlock();
    for (pads) |pad| {
        const p = pad orelse continue;
        defer _ = p.Release();
        _ = Readings.add(self, @intFromPtr(p.vtbl.GetCurrentReading), input.hooking) catch |err| log.warn("can't hide a gamepad from the game: {t}", .{err});
        _ = Vibrations.add(self, @intFromPtr(p.vtbl.put_Vibration), input.hooking) catch |err| log.warn("can't stop a gamepad's vibration: {t}", .{err});
    }
}

fn getGamepads(self: *Gaming, original: MethodOf("IGamepadStatics", "get_Gamepads"), s: *G.IGamepadStatics, out: **G.IVectorView_Gamepad) HRESULT {
    const result = original(s, out);
    if (!com.ok(result) or input.bypass.active()) return result;
    var pads: [input.max_pads]?*G.IGamepad = @splat(null);
    fill(out.*, &pads);
    self.learn(pads);
    return result;
}

fn getCurrentReading(self: *Gaming, original: MethodOf("IGamepad", "GetCurrentReading"), pad: *G.IGamepad, out: *Reading) HRESULT {
    const result = original(pad, out);
    if (!com.ok(result) or input.bypass.active()) return result;
    strip(out, hiddenOf(self.router), !self.router.gameHas(.pad));
    return result;
}

fn putVibration(self: *Gaming, original: MethodOf("IGamepad", "put_Vibration"), pad: *G.IGamepad, v: G.GamepadVibration) HRESULT {
    if (input.bypass.active()) return original(pad, v);
    self.motors.lock.lock();
    defer self.motors.lock.unlock();
    const out = self.motors.heard(pad, v);
    // This may call XInput, which we hook too
    input.bypass.begin();
    defer input.bypass.end();
    return original(pad, out);
}

fn MethodOf(comptime interface: []const u8, comptime method: []const u8) type {
    return @FieldType(@field(G, interface).VTable, method);
}

const tests = struct {
    const testing = std.testing;

    test "readings in our terms, and stripped" {
        var r: Reading = .{ .Buttons = .{ .A = true, .Menu = true, .DPadUp = true }, .LeftTrigger = 1, .LeftThumbstickX = -1 };
        const p = padOf(r);
        try testing.expectEqual(input.padBitOf(.a) | input.padBitOf(.start) | input.padBitOf(.dpadUp) | input.padBitOf(.leftTrigger), p.buttons);
        try testing.expectEqual(-1, p.leftX);
        strip(&r, input.padBitOf(.start) | input.padBitOf(.leftTrigger), false);
        try testing.expectEqual(Reading{ .Buttons = .{ .A = true, .DPadUp = true }, .LeftThumbstickX = -1 }, r);
        strip(&r, 0, true);
        try testing.expectEqual(0, r.LeftThumbstickX);
    }

    test "the game's list is hooked" {
        defer testing.expect(hook.deinit()) catch @panic("a call never left a hook");
        var router: Router = .for_tests;
        const self = create(testing.allocator, &router) catch return error.SkipZigTest;
        defer testing.expect(self.destroy(testing.allocator)) catch @panic("a call never left a hook");
        try testing.expectEqual(1, Lists.count());
        // Goes through the hook even without controllers
        const initialized = initialize();
        defer if (initialized) WinRT.RoUninitialize();
        const s = statics().?;
        defer _ = s.Release();
        for (gamepads(s)) |pad| if (pad) |p| {
            try testing.expect(Readings.covers(@intFromPtr(p.vtbl.GetCurrentReading)));
            _ = p.Release();
        }
    }
};

test {
    _ = tests;
}
