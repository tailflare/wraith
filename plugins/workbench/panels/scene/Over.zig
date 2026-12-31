//! The selection over the game while the workbench is open, if the player has it so. There the gizmo takes the game's mouse and keyboard while it's up, for its handles and keys.

const std = @import("std");
const Settings = @import("wraith_workbench").Wraith.Workbench;
const lib_view = @import("lib_view");
const wraith = @import("wraith");
const Marks = @import("plugins_shared").Marks;
const Handles = @import("plugins_shared").Handles;
const gizmo = @import("plugins_shared").gizmo;
const Ui = @import("wraith_ui").Wraith.Ui;
const W = wraith.Wraith;

const Over = @This();

const io = @import("shared_builtin").io;

api: W.Api,
marks: Marks,
handles: Handles,

/// Pushed while the gizmo's up. Workbench thread only.
mode: W.PushedMode = .none,

/// Guards `pressed`.
lock: std.Io.Mutex = .init,

/// The last key pressed over the game while the gizmo's up.
pressed: ?Ui.Chord = null,

pub const Followed = struct {
    /// A click in the game changed the selection.
    selected: bool,

    /// Escape was pressed over the game.
    cleared: bool,
};

/// It can't be moved after this.
pub fn open(x: *Over, a: std.mem.Allocator, api: W.Api) void {
    x.* = .{ .api = api, .marks = .init(a, api), .handles = .init(a, api, &x.marks) };
    x.handles.mode.store(.move, .release);
    x.marks.setOnGame(api.settings().of(Settings.SceneLook).get().onGame);
    x.marks.open();
    x.handles.open();
}

/// Once the workbench's thread has ended.
pub fn close(x: *Over) void {
    x.takeInput(false);
    x.handles.close();
    x.marks.close();
}

/// Each frame, before anything's built.
pub fn follow(x: *Over, keys: *const Settings.SceneKeys) Followed {
    const selected = x.marks.follow(true);
    x.handles.follow(true);
    x.takeInput(x.isOnGame() and x.handles.up.load(.acquire));
    return .{ .selected = selected, .cleared = x.heed(keys) };
}

pub fn isOnGame(x: *const Over) bool {
    return x.marks.on_game.load(.acquire);
}

pub fn setOnGame(x: *Over, on: bool) void {
    x.marks.setOnGame(on);
    x.api.settings().of(Settings.SceneLook).set(.{ .onGame = on });
}

/// The workbench is closed, so nothing's over the game.
pub fn hide(x: *Over) void {
    x.marks.setPicking(false);
    _ = x.marks.follow(false);
    x.handles.follow(false);
    x.takeInput(false);
}

fn takeInput(x: *Over, on: bool) void {
    if (on == (x.mode.table != null)) return;
    x.marks.clicks_on_game.store(on, .release);
    if (on) {
        x.mode = x.api.input().pushMode(.{ .takes = .{ .mouse = true, .keyboard = true }, .cursor = true }, .init(x, modeChanged), .init(x, heard));
        return;
    }
    x.mode.drop();
    x.mode = .none;
}

fn modeChanged(_: *Over, _: bool) void {}

fn heard(x: *Over, e: W.InputEvent) void {
    const what = e.what.get() orelse return;
    switch (what) {
        .press => |control| {
            const mods = x.api.input().mods();
            x.lock.lockUncancelable(io);
            defer x.lock.unlock(io);
            x.pressed = .{ .control = control, .mods = mods };
        },
        .axis => |axis| if (axis.control.get()) |control| if (control == .mouseAxis and control.mouseAxis == .wheelY) {
            _ = x.marks.step(-axis.value);
        },
        else => {},
    }
}

/// Does what was pressed over the game. True for Escape.
fn heed(x: *Over, keys: *const Settings.SceneKeys) bool {
    const pressed = blk: {
        x.lock.lockUncancelable(io);
        defer x.lock.unlock(io);
        defer x.pressed = null;
        break :blk x.pressed orelse return false;
    };
    if (lib_view.keys.has(lib_view.keys.fixed("Escape").slice(), pressed)) return true;
    gizmo.heed(&x.handles, keys, pressed, isOn);
    return false;
}

fn isOn(pressed: Ui.Chord, keys: []const Ui.Chord) bool {
    return lib_view.keys.has(keys, pressed);
}
