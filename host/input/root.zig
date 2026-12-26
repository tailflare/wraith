//! The game's input: a router that decides who gets each press, and hooks on every input API.

const std = @import("std");
const os = @import("lib_os");
const hook = @import("host_hook");
const wraith = @import("wraith");

const controls = @import("controls.zig");

pub const Router = @import("Router.zig");
pub const Input = @import("Input.zig");
pub const Focus = @import("Focus.zig");
pub const Ime = @import("Ime.zig");
pub const Sender = @import("Sender.zig");
pub const messages = @import("messages.zig");

pub const W = wraith.Wraith;
pub const Control = controls.Control;
pub const Chord = controls.Chord;
pub const KeySet = controls.KeySet;
pub const ForKeys = controls.ForKeys;
pub const keyIndex = controls.keyIndex;
pub const bitOf = controls.bitOf;
pub const padBitOf = controls.padBitOf;
pub const members = controls.members;
pub const max_pads = controls.max_pads;

/// Who gets an input, assigned by the caller. `Router` has a few built in.
pub const Owner = u16;

/// Where and when an input happened. See `Wraith.InputEvent`.
pub const Origin = struct {
    /// An `HWND`, 0 for controllers.
    window: usize = 0,

    time: u32 = 0,
    source: W.InputSource = .injected,
    ours: bool = false,
};

/// How our hooks go in. Games call these many times a frame, too often for each to be a task.
pub const hooking: hook.Hook.Options = .{ .by = .{ .name = "Wraith" }, .direct = true };

/// Our own reads, which every gate lets through. Each thread's, and nests.
pub const bypass = struct {
    var depth: os.thread.Count = .{};

    pub fn begin() void {
        _ = depth.enter();
    }

    pub fn end() void {
        _ = depth.leave();
    }

    pub fn active() bool {
        return depth.get() != 0;
    }
};

test {
    _ = controls;
    _ = Router;
    _ = messages;
    _ = @import("raw.zig");
    _ = @import("held.zig");
    _ = @import("xinput.zig");
    _ = @import("Pads.zig");
    _ = @import("Motors.zig");
    _ = @import("GamingInput.zig");
    _ = @import("GameInput.zig");
    _ = @import("DInput.zig");
    _ = @import("tests.zig");
}
