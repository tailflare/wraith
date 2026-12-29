//! The player's input to fly the camera, from the game or tool windows. The cursor stays visible, and a held button on the game locks it to look around.

const std = @import("std");
const os = @import("lib_os");
const wraith = @import("wraith");
const Ui = @import("wraith_ui").Wraith.Ui;
const Flight = @import("Flight.zig");
const W = wraith.Wraith;
const Skry = wraith.Skry;

const FlyingInput = @This();

/// Held to do something for as long, by the name of its key's setting.
const Held = enum { forward, back, left, right, up, down, faster, slower, turnLeft, turnRight, lookUp, lookDown, rollLeft, rollRight, zoomIn, zoomOut };

const Flag = os.atomic.Value(bool);
const everything: W.InputDevices = .{ .keyboard = true, .mouse = true, .pads = true };

api: W.Api = .none,
flying: W.Setting(W.Flying) = .none,

/// Whether the mode it takes the input by counts, as the bar's isn't open over it.
has_input: Flag = .init(false),

/// The mouse turns it, as its button's held.
looking: Flag = .init(false),

/// The button went down on the game, so it starts turning next frame.
wants_look: Flag = .init(false),

/// The mouse was over the game last frame, not over any UI, and the game was visible.
over: Flag = .init(false),

drawn: Flag = .init(false),

/// It has the game's input.
from_game: Flag = .init(false),

/// For `look_mode`, which the render thread pushes. Null while it can't turn.
look_lock: os.sync.Mutex = .{},

look_mode: ?W.PushedMode = null,

/// For what follows.
lock: os.sync.Mutex = .{},

feel: W.Flying = .{},

/// How many of its keys are down.
held: std.enums.EnumArray(Held, u8) = .initFill(0),

/// How far the mouse has moved since the last frame, in pixels, and the wheel in notches.
mouse: [2]f64 = .{ 0, 0 },

wheel: f64 = 0,
levels: bool = false,

// The game's thread's

from: ?W.FlyFrom = null,
mode: W.PushedMode = .none,
mode_is: W.InputMode = .{},
layer: Skry.Owned = .none,

// From the host

hears: Skry.Owned = .none,
frames: Skry.Owned = .none,
follows: Skry.Owned = .none,
game_keys: W.InputContext = .none,

/// The same keys, in tool windows too.
tool_keys: W.InputContext = .none,

pub fn start(h: *FlyingInput, api: W.Api) !void {
    h.api = api;
    h.flying = api.settings().of(W.Flying);
    h.follow(h.flying.get());
    h.follows = h.flying.changed(.init(h, follow));
    const input = api.input();
    h.game_keys = input.context(false);
    h.tool_keys = input.context(false);
    h.hears = input.observe(.init(h, hear));
    h.frames = api.phases().before(W.DrawUi, .init(h, frame));
    inline for (.{ h.follows, h.game_keys, h.tool_keys, h.hears, h.frames }) |x| if (x.table == null) return error.Closing;
    inline for (comptime std.enums.values(Held)) |what| {
        _ = try h.game_keys.bindKey(W.FlyingKeys, @tagName(what), .{ .inTools = false, .held = true }, .init(h, whileHeld(what)));
        _ = try h.tool_keys.bindKey(W.FlyingKeys, @tagName(what), .{ .held = true }, .init(h, whileHeld(what)));
    }
    _ = try h.game_keys.bindKey(W.FlyingKeys, "level", .{ .inTools = false, .held = true }, .init(h, level));
    _ = try h.tool_keys.bindKey(W.FlyingKeys, "level", .{ .held = true }, .init(h, level));
}

pub fn stop(h: *FlyingInput) void {
    h.take(null);
    inline for (.{ &h.game_keys, &h.tool_keys, &h.hears, &h.frames, &h.follows }) |x| {
        x.drop();
        x.* = .none;
    }
}

/// How long it takes to get to where it's told to be, in seconds.
pub fn smoothing(h: *FlyingInput) f64 {
    h.lock.lock();
    defer h.lock.unlock();
    return h.feel.smoothing;
}

fn follow(h: *FlyingInput, to: W.Flying) void {
    h.lock.lock();
    defer h.lock.unlock();
    h.feel = to;
}

/// Takes input from there, or gives it back with null. On the game's thread.
pub fn take(h: *FlyingInput, from: ?W.FlyFrom) void {
    if (h.from == from) return h.keepMode();
    if (h.from == .game) h.letGameGo();
    if (h.from == .picture) h.tool_keys.enable(false);
    h.from = from;
    {
        h.lock.lock();
        defer h.lock.unlock();
        // A held key's release isn't heard once its context is off
        h.held = .initFill(0);
        h.mouse = .{ 0, 0 };
        h.wheel = 0;
        h.levels = false;
    }
    const to = from orelse return;
    if (to == .picture) h.tool_keys.enable(true);
    if (to != .game) return;
    h.mode_is = h.modeNow();
    h.mode = h.api.input().pushMode(h.mode_is, .init(h, inputChanged), .from(ignore));
    h.layer = h.api.overlay().add(.under, .init(h, draw));
    h.wants_look.store(false, .release);
    {
        h.look_lock.lock();
        defer h.look_lock.unlock();
        h.look_mode = .none;
    }
    h.from_game.store(true, .release);
    h.game_keys.enable(true);
}

fn letGameGo(h: *FlyingInput) void {
    h.from_game.store(false, .release);
    h.game_keys.enable(false);
    {
        h.look_lock.lock();
        defer h.look_lock.unlock();
        h.stopLooking();
        h.look_mode = null;
    }
    h.layer.drop();
    h.layer = .none;
    h.mode.drop();
    h.mode = .none;
    h.has_input.store(false, .release);
}

fn keepMode(h: *FlyingInput) void {
    if (h.mode.table == null) return;
    const mode = h.modeNow();
    if (!std.meta.eql(mode, h.mode_is)) h.mode.set(mode);
    h.mode_is = mode;
}

/// Shows the cursor, unless moving the mouse turns the camera by itself.
fn modeNow(h: *FlyingInput) W.InputMode {
    h.lock.lock();
    defer h.lock.unlock();
    const always = h.feel.look == .always;
    return .{ .takes = everything, .cursor = !always, .holdMouse = always };
}

fn inputChanged(h: *FlyingInput, has: bool) void {
    h.has_input.store(has, .release);
}

/// What it takes is heard by `hear` and its keys.
fn ignore(_: W.InputEvent) void {}

fn unheard(_: bool) void {}

fn whileHeld(comptime what: Held) fn (*FlyingInput, W.InputEvent) void {
    return struct {
        fn heard(h: *FlyingInput, e: W.InputEvent) void {
            h.lock.lock();
            defer h.lock.unlock();
            const n = h.held.getPtr(what);
            switch (e.what.get() orelse return) {
                .press => n.* +|= 1,
                // One that was down as it started wasn't counted
                .release => n.* -|= 1,
                else => {},
            }
        }
    }.heard;
}

fn level(h: *FlyingInput, e: W.InputEvent) void {
    if ((e.what.get() orelse return) != .press) return;
    h.lock.lock();
    defer h.lock.unlock();
    h.levels = true;
}

/// From a tool's own picture.
pub fn moveMouse(h: *FlyingInput, x: f64, y: f64, wheel: f64) void {
    h.lock.lock();
    defer h.lock.unlock();
    h.mouse[0] += x;
    h.mouse[1] += y;
    h.wheel += wheel;
}

/// The mouse, whoever is using it.
fn hear(h: *FlyingInput, e: W.InputEvent) void {
    if (e.ours or !h.from_game.load(.acquire)) return;
    const look = look: {
        h.lock.lock();
        defer h.lock.unlock();
        break :look h.feel.look;
    };
    const x = switch (e.what.get() orelse return) {
        .press => |control| {
            const pressed = switch (control.get() orelse return) {
                .mouseButton => |b| b,
                else => return,
            };
            if (look != .always and pressed == buttonOf(look) and h.over.load(.acquire)) h.wants_look.store(true, .release);
            return;
        },
        .axis => |x| x,
        else => return,
    };
    const axis = switch (x.control.get() orelse return) {
        .mouseAxis => |axis| axis,
        else => return,
    };
    const turns = h.looking.load(.acquire) or (look == .always and h.has_input.load(.acquire));
    switch (axis) {
        .moveX => if (turns) h.moveMouse(x.value, 0, 0),
        .moveY => if (turns) h.moveMouse(0, x.value, 0),
        .wheelY => if (turns or h.over.load(.acquire)) h.moveMouse(0, 0, x.value),
        else => {},
    }
}

fn buttonOf(look: W.LookWith) Ui.MouseButton {
    return switch (look) {
        .middle => .middle,
        .left => .left,
        else => .right,
    };
}

// On the render thread

/// Holds the mouse while its button is down on the game. Pushed above whoever has the mouse, so it works with the bar open.
fn frame(h: *FlyingInput) void {
    if (!h.drawn.swap(false, .acq_rel)) h.over.store(true, .release);
    const wants = h.wants_look.swap(false, .acq_rel);
    if (!wants and !h.looking.load(.acquire)) return;
    const button = with: {
        h.lock.lock();
        defer h.lock.unlock();
        break :with buttonOf(h.feel.look);
    };
    const held = h.api.input().isHeld(.of(.{ .mouseButton = button }));
    h.look_lock.lock();
    defer h.look_lock.unlock();
    const mode = h.look_mode orelse return;
    if (!held) return h.stopLooking();
    if (mode.table != null) return;
    h.look_mode = h.api.input().pushMode(.{ .takes = everything, .holdMouse = true }, .from(unheard), .from(ignore));
    h.looking.store(true, .release);
}

/// Under `look_lock`.
fn stopLooking(h: *FlyingInput) void {
    h.looking.store(false, .release);
    const mode = h.look_mode orelse return;
    mode.drop();
    h.look_mode = .none;
}

fn draw(h: *FlyingInput, d: Ui.Draw) void {
    h.over.store(d.hovered(), .release);
    h.drawn.store(true, .release);
}

// On the game's thread

/// The input since the last frame. The wheel changes the speed, or if it `orbits` goes closer.
pub fn next(h: *FlyingInput, seconds: f64, orbits: bool) Flight.Input {
    const radians = std.math.pi / 180.0;
    const input = h.api.input();
    const none = std.mem.zeroes(W.PadAxes);
    const pads: W.PadAxes = if (h.from == .game and !input.gameHas(.pad)) input.padAxes(null) orelse none else none;
    h.lock.lock();
    const wheel = h.wheel;
    h.wheel = 0;
    const turned = wheel != 0 and !orbits;
    if (turned) h.feel.speed = std.math.clamp(h.feel.speed * std.math.pow(f64, 1.2, wheel), 0.1, 100);
    const feel = h.feel;
    const turn = feel.turning * radians * seconds;
    const up: f64 = if (feel.inverted) -1 else 1;
    const out: Flight.Input = .{
        .seconds = seconds,
        .move = .init(
            h.way(.right, .left) + past(pads.leftX),
            h.way(.up, .down) + pads.rightTrigger - pads.leftTrigger,
            h.way(.forward, .back) + past(pads.leftY),
        ),
        .right = h.mouse[0] * feel.mouse * radians + (h.way(.turnRight, .turnLeft) + past(pads.rightX)) * turn,
        .up = up * (-h.mouse[1] * feel.mouse * radians + past(pads.rightY) * turn) + h.way(.lookUp, .lookDown) * turn,
        .roll = h.way(.rollLeft, .rollRight) * 45 * radians * seconds,
        .zoom = h.way(.zoomIn, .zoomOut) * seconds,
        .closer = if (orbits) wheel else 0,
        .level = h.levels,
        .speed = feel.speed * std.math.pow(f64, 4, h.way(.faster, .slower)),
        .smoothing = feel.smoothing,
    };
    h.mouse = .{ 0, 0 };
    h.levels = false;
    h.lock.unlock();
    // So panels show it
    if (turned) h.flying.set(feel);
    return out;
}

/// 1 while `one` is held, -1 while `other` is, and 0 for both. Under the lock.
fn way(h: *const FlyingInput, one: Held, other: Held) f64 {
    return @as(f64, @floatFromInt(@intFromBool(h.held.get(one) > 0))) - @as(f64, @floatFromInt(@intFromBool(h.held.get(other) > 0)));
}

/// A stick's past where it rests, from 0 there to 1 at its end.
fn past(x: f64) f64 {
    const rest = 0.2;
    return std.math.sign(x) * @max(@abs(x) - rest, 0) / (1 - rest);
}
