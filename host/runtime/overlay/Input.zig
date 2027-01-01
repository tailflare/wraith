//! Player input for the overlay: all of it with the bar open, or only what's over it if the game uses a pointer. On the render thread.

const std = @import("std");
const math = @import("lib_math");
const kit = @import("lib_ui");
const wraith = @import("wraith");
const give = @import("../ui/give.zig");
const Router = @import("../input/Input.zig");
const Viewports = @import("../ui/Viewports.zig");
const Picker = @import("../ui/Picker.zig");
const W = wraith.Wraith;
const Ui = @import("wraith_ui").Wraith.Ui;
const Skry = wraith.Skry;

const Input = @This();

input: W.Input = .none,

/// The host's, for who's over whom.
router: *Router = undefined,

windows: W.Windows = .none,
surface: *kit.Surface = undefined,
viewports: *Viewports = undefined,
pages: *kit.Windows = undefined,

/// It takes a key before the surface hears it.
picker: *Picker = undefined,

hears: Skry.Owned = .none,

/// An input mode, pushed while our UI uses the mouse or keyboard, and its settings.
pushed: W.PushedMode = .none,
mode: W.InputMode = .{},

/// Another mode shows the cursor, so the mouse is ours over the game too.
shown: bool = false,

/// Some of our UI is over the game.
on: bool = false,

/// The surface was told the mouse isn't on it.
away: bool = true,

/// The focused window in the last frame, if it's the game's or ours, or 0.
front: usize = 0,

/// The keyboard went elsewhere, so clear our focus next frame.
lost: bool = false,

/// Pixels of the game's frame for each of its window's.
stretch: math.Vec2f = .{ .x = 1, .y = 1 },

typing: W.TextBox = .none,

/// Don't move it after this, as callbacks point at it.
pub fn open(i: *Input, api: W.Api, router: *Router, viewports: *Viewports, pages: *kit.Windows, picker: *Picker) error{Closing}!void {
    i.* = .{ .input = api.input(), .router = router, .windows = viewports.windows, .surface = viewports.surface, .viewports = viewports, .pages = pages, .picker = picker };
    i.hears = i.input.observe(.init(i, heard));
    if (i.hears.table == null) return error.Closing;
}

pub fn close(i: *Input) void {
    if (i.hears.table == null) return;
    i.hears.drop();
    i.take(.{});
    i.stopTyping();
}

fn stopTyping(i: *Input) void {
    if (i.typing != .none) i.input.setTyping(.none);
    i.typing = .none;
    _ = i.viewports.typeIn(null, .none);
}

/// Call before each frame on `f`. `open_` is whether the bar is open, or only toasts and pinned windows are showing. A `dialog` takes all input.
pub fn before(i: *Input, f: *const W.Frame, open_: bool, dialog: bool, says: W.GameMouseSaid) void {
    const points = switch (says) {
        .point => true,
        .look => false,
        else => i.input.gameMouse() == .point,
    };
    // The mouse is ours over the game, as the cursor's shown for it
    if (!(i.pushed.table != null and i.pushed.isActive())) i.shown = i.input.mode().cursor;
    const shown = i.shown;
    const window = i.windows.clientRect(f.window);
    if (window.width > 0 and window.height > 0) i.stretch = .{
        .x = @as(f32, @floatFromInt(f.size.width)) / @as(f32, @floatFromInt(window.width)),
        .y = @as(f32, @floatFromInt(f.size.height)) / @as(f32, @floatFromInt(window.height)),
    };
    const on = open_ or dialog or points or shown;
    const mouse = i.windows.mouse();
    const each: math.Vec2f = .{ .x = f.dpiScale / i.stretch.x, .y = f.dpiScale / i.stretch.y };
    i.viewports.before(.{ .handle = f.window, .each = each, .one = each.x, .on = !f.fullscreen });
    i.pages.screens = if (i.viewports.on) i.viewports.screens.items else &.{};
    i.follow(f.window);
    const ours = i.viewports.underCursor();
    const at: math.Point = .{ .x = mouse.at.x - window.x, .y = mouse.at.y - window.y };
    const io = i.surface.io;
    // A window over the game, like a tool's, has the mouse, but not in the middle of a drag that began here
    const covered = i.windows.underCursor() != i.windows.game() and std.mem.findScalar(bool, &io.MouseDown, true) == null;
    // Nor while another UI over ours has it
    const in = !covered and !i.input.otherHasMouse() and at.x >= 0 and at.y >= 0 and at.x < @as(i32, @intCast(window.width)) and at.y < @as(i32, @intCast(window.height));
    // Wherever it's been while nothing was told of it
    if (on and !i.on) i.moved(at);
    // The game's title bar doesn't tell of it, nor does another window
    if (!(on and in) and !ours and !i.viewports.holds()) i.leave();
    i.on = on;
    // ImGui forgets it as the focus goes, and isn't told again till it moves
    if (on and in and !ours and i.front == f.window and io.MousePos.x == -std.math.floatMax(f32)) i.moved(at);
    const all = dialog or (open_ and !points);
    // Where another mode shows the cursor, the mouse is heard anyway, so it's only taken with the keyboard
    const keys = all or (on and io.WantCaptureKeyboard);
    const clicks = all or (on and !shown and io.WantCaptureMouse) or (shown and keys);
    i.take(.{ .takes = .{ .mouse = clicks, .keyboard = keys }, .cursor = shown and (clicks or keys) });
    // Ours, where the game's hidden its own, but not where a mode has to turn something
    io.MouseDrawCursor = all and !mouse.visible and !ours and !i.input.mode().holdMouse;
}

/// Tracks focus between the game, overlay windows and other plugins' windows.
fn follow(i: *Input, game: usize) void {
    const front = i.windows.focused();
    defer i.front = front;
    if (front == i.front or front == 0) return;
    if (i.viewports.isOurs(front)) return i.pages.back();
    if (front != game) i.lost = true else if (i.viewports.isOurs(i.front)) i.pages.leave();
}

/// Call after each frame. Moves the IME to the active text box.
pub fn after(i: *Input) void {
    const s = i.surface;
    const box = Viewports.boxOf(s);
    const typing = if (i.viewports.typeIn(s.typing, box)) .none else box;
    if (typing != i.typing) i.input.setTyping(typing);
    i.typing = typing;
    const at = s.caret orelse return;
    if (i.viewports.windowOf(at.viewport)) |w| {
        return w.placeCaret(.{ .x = @intFromFloat(at.at.x / i.stretch.x), .y = @intFromFloat(at.at.y / i.stretch.x) }, @intFromFloat(at.height / i.stretch.x));
    }
    i.input.placeCaret(.{ .x = @intFromFloat(at.at.x / i.stretch.x), .y = @intFromFloat(at.at.y / i.stretch.y) }, @intFromFloat(at.height / i.stretch.y));
}

/// Call when none of our UI is showing.
pub fn rest(i: *Input) void {
    if (!i.on and i.away and i.pushed.table == null) return;
    i.on = false;
    i.take(.{});
    i.leave();
    i.surface.focus(false);
    i.stopTyping();
}

fn leave(i: *Input) void {
    if (!i.away) i.surface.mouse(null);
    i.away = true;
}

/// Pushed while it takes anything, and changed in place after.
fn take(i: *Input, mode: W.InputMode) void {
    const any = mode.takes.mouse or mode.takes.keyboard;
    if (!any) {
        i.pushed.drop();
        i.pushed = .none;
        i.mode = .{};
        return;
    }
    if (i.pushed.table == null) {
        i.pushed = i.input.pushMode(mode, .init(i, changed), .init(i, ignored));
    } else if (!std.meta.eql(mode, i.mode)) i.pushed.set(mode);
    i.mode = mode;
}

fn changed(_: *Input, _: bool) void {}

/// `heard` hears it already.
fn ignored(_: *Input, _: W.InputEvent) void {}

/// Whether we get it: no other mode has it, except the mouse if that shows the cursor.
fn gets(i: *const Input, device: W.InputDevice) bool {
    if (device == .mouse and i.input.otherHasMouse()) return false;
    if (device == .mouse and i.shown) return true;
    if (i.pushed.table != null and i.pushed.isActive()) return if (device == .mouse) i.mode.takes.mouse else i.mode.takes.keyboard;
    return i.input.gameHas(device);
}

fn moved(i: *Input, at: math.Point) void {
    i.away = false;
    i.surface.mouse(.{ .x = @as(f32, @floatFromInt(at.x)) * i.stretch.x, .y = @as(f32, @floatFromInt(at.y)) * i.stretch.y });
}

fn heard(i: *Input, e: W.InputEvent) void {
    if (e.to == .binding) return;
    const ours = e.ours and i.viewports.isOurs(e.window);
    // Another plugin's window
    if (e.ours and !ours) return;
    const what = e.what.get() orelse return;
    if (ours) switch (what) {
        .cursor => i.viewports.heardFrom(e.window),
        .press, .release => |control| if ((control.get() orelse return) == .mouseButton) i.viewports.heardFrom(e.window),
        .axis => i.viewports.heardFrom(e.window),
        else => {},
    };
    const mouse = ours or (i.on and i.gets(.mouse));
    const keyboard = ours or (i.on and i.gets(.keyboard));
    switch (what) {
        .cursor => |at| if (ours) {
            i.away = false;
            i.viewports.mouseAt(at.screen);
        } else if (i.on and !i.input.otherHasMouse()) i.moved(at.at),
        .press => |control| {
            if (!ours and mouse and control.get() != null and control.get().? == .mouseButton and i.surface.io.WantCaptureMouse) i.router.raise();
            if (!i.picker.hear(control, true)) i.pressed(control, true, mouse, keyboard);
        },
        .repeat => |control| i.pressed(control, true, false, keyboard),
        .release => |control| if (!i.picker.hear(control, false)) i.pressed(control, false, mouse, keyboard),
        .text => |letter| if (keyboard and letter >= 32) i.surface.char(@intCast(letter)),
        .axis => |a| if (mouse) give.axis(i.surface, a),
        // What the game may freeze on has nothing hovered
        .focusLost => {
            i.surface.focus(false);
            i.lost = true;
        },
    }
}

/// Releases are handled whoever has the input, so no key stays held here.
fn pressed(i: *Input, control: Ui.Control, down: bool, mouse: bool, keyboard: bool) void {
    switch (control.get() orelse return) {
        .key => if (down and !keyboard) return,
        .mouseButton => if (down and !mouse) {
            // The game or another UI was clicked, so deselect our windows
            if (!i.on or i.input.otherHasMouse()) i.lost = true;
            return;
        },
        else => return,
    }
    give.control(i.surface, i.input, control, down);
}
