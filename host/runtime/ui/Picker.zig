//! Listens for the next key pressed, with bindings paused. Escape, a click elsewhere or being hidden stops it. One thread only.

const std = @import("std");
const kit = @import("lib_ui");
const W = @import("wraith").Wraith;
const Ui = @import("wraith_ui").Wraith.Ui;

const Picker = @This();

input: W.Input,

/// For which of what has keys, by its id.
listening: ?u64 = null,

/// Frames since that was last seen.
unseen: u8 = 0,

/// What the last click stopped, so a click on its own button does only that.
stopped: ?u64 = null,
pressed: ?Pressed = null,

/// A modifier pressed while listening. It becomes the key if it's released before another is pressed.
modifier: ?Ui.Control = null,

pub const Pressed = struct { id: u64, chord: Ui.Chord };

/// Its button's clicked.
pub fn toggle(p: *Picker, id: u64) void {
    const stopped = p.stopped == id;
    p.stopped = null;
    p.listening = if (stopped) null else id;
    p.unseen = 0;
}

pub fn stop(p: *Picker) void {
    p.listening = null;
    p.pressed = null;
}

/// Asked when it's drawn.
pub fn isListening(p: *Picker, id: u64) bool {
    if (p.listening != id) return false;
    p.unseen = 0;
    return true;
}

pub fn take(p: *Picker) ?Pressed {
    defer p.pressed = null;
    return p.pressed;
}

/// Each frame, before what wants keys is drawn.
pub fn step(p: *Picker) void {
    if (p.listening == null) return;
    p.unseen += 1;
    if (p.unseen > 3) p.stop() else p.input.pauseBindings();
}

/// For widgets that pick keys. It stays where it is.
pub fn chords(p: *Picker) kit.Widgets.Chords {
    return .{ .ctx = p, .toggled = toggled, .listens = listens, .heard = heard };
}

fn of(ctx: *anyopaque) *Picker {
    return @ptrCast(@alignCast(ctx));
}

fn toggled(ctx: *anyopaque, id: u32) void {
    of(ctx).toggle(id);
}

fn listens(ctx: *anyopaque, id: u32) bool {
    return of(ctx).isListening(id);
}

fn heard(ctx: *anyopaque, a: std.mem.Allocator, id: u32) ?[]const u8 {
    const p = of(ctx);
    const k = p.pressed orelse return null;
    if (k.id != id) return null;
    p.pressed = null;
    return a.dupe(u8, p.input.chordText(k.chord).slice()) catch null;
}

fn isModifier(k: Ui.Key) bool {
    return switch (k) {
        .leftCtrl, .rightCtrl, .leftShift, .rightShift, .leftAlt, .rightAlt, .leftSuper, .rightSuper => true,
        else => false,
    };
}

/// Whether it takes `control`, which was pressed or released.
pub fn hear(p: *Picker, control: Ui.Control, down: bool) bool {
    const what = control.get() orelse return false;
    if (!down) {
        const id = p.listening orelse return false;
        const alone = if (p.modifier) |m| std.meta.eql(m.get(), what) else false;
        p.modifier = null;
        if (!alone) return false;
        p.listening = null;
        p.pressed = .{ .id = id, .chord = .{ .control = control } };
        return true;
    }
    p.modifier = null;
    if (what == .mouseButton and (what.mouseButton == .left or what.mouseButton == .right)) {
        p.stopped = p.listening;
        p.listening = null;
        return false;
    }
    const id = p.listening orelse return false;
    if (what == .key and what.key == .escape) {
        p.listening = null;
        return true;
    }
    // A modifier waits for the next key, or counts as the key if it's released first
    if (what == .key and isModifier(what.key)) {
        p.modifier = control;
        return true;
    }
    p.listening = null;
    p.pressed = .{ .id = id, .chord = .{ .control = control, .mods = if (what == .padButton) .{} else p.input.mods() } };
    return true;
}
