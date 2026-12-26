//! The player's fullscreen and recording settings, and a dialog if the game was already in exclusive fullscreen.

const std = @import("std");
const wraith = @import("wraith");
const Ui = @import("wraith_ui").Wraith.Ui;
const Saved = @import("wraith_shell").Wraith.Shell;
const atomic = @import("lib_atomic");
const W = wraith.Wraith;
const Skry = wraith.Skry;

const Fullscreen = @This();

const io = @import("shared_builtin").io;

api: W.Api,
changes: Skry.Owned = .none,
frames: Skry.Owned = .none,
dialog: W.Panel = .none,
borderless: atomic.Value(bool) = .init(true),

/// It's been seen in exclusive fullscreen. The render thread's.
seen: bool = false,

/// Over `said`.
lock: std.Io.Mutex = .init,
said: Skry.Owned = .none,
unrecorded: Skry.Owned = .none,

pub fn start(f: *Fullscreen) !void {
    const display = f.api.settings().of(Saved.Display);
    f.follow(display.get());
    f.changes = display.changed(.init(f, follow));
    f.dialog = f.api.panels().dialog(.{ .key = .from("fullscreen"), .title = .from("THE GAME IS IN FULLSCREEN"), .width = 540, .open = false }, .init(f, build), .none);
    f.frames = f.api.phases().on(W.DrawUi, .init(f, look));
    if (f.changes.table == null or f.dialog.table == null or f.frames.table == null) return error.Closing;
}

/// In a task.
pub fn stop(f: *Fullscreen) void {
    inline for (.{ &f.changes, &f.frames, &f.dialog, &f.said, &f.unrecorded }) |x| {
        x.drop();
        x.* = .none;
    }
}

fn follow(f: *Fullscreen, to: Saved.Display) void {
    f.lock.lockUncancelable(io);
    defer f.lock.unlock(io);
    f.borderless.store(to.borderless, .release);
    // The new one first, so the default never applies in between
    const before = f.said;
    f.said = f.api.graphics().fullscreen(.{ .borderless = to.borderless });
    before.drop();
    if (to.recordsRendering) {
        f.unrecorded.drop();
        f.unrecorded = .none;
    } else if (f.unrecorded.table == null) f.unrecorded = f.api.graphics().record(false);
}

/// Each frame, as a game can come back to fullscreen after Wraith is attached.
fn look(f: *Fullscreen) void {
    if (f.seen) return;
    const frame = f.api.graphics().frame() orelse return;
    if (!frame.fullscreen) return;
    f.seen = true;
    if (f.borderless.load(.acquire)) f.dialog.setOpen(true);
}

fn build(f: *Fullscreen, ui: Ui.View) void {
    const in = ui.with(.{ .spacing = 12 }).column();
    in.text("Wraith works best with the game in a window or a borderless window. In fullscreen, no other window can show over it, and switching to one can minimize the game.");
    in.text("Next time, start the game with Wraith. It then gets a borderless window, whatever its own display settings are.");
    in.with(.{ .tone = .soft }).text("For now, you can change to windowed or borderless in the game's display settings.");
    const row = in.row();
    row.with(.{ .key = .from("rest"), .grow = 1 }).gap();
    row.with(.{ .key = .from("ok"), .tone = .main }).button("OK", .init(f, close));
}

fn close(f: *Fullscreen) void {
    f.dialog.setOpen(false);
}
