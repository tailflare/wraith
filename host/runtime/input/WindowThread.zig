//! Runs tasks on the game window's thread. A message wakes it, so the game must be pumping them.

const os = @import("lib_os");
const window = @import("lib_window");
const lib = @import("host_input");
const Fibers = @import("host_fibers").Fibers;

const WindowThread = @This();

/// Null until the game's window is found.
hooked: *const ?*lib.Input,

place: Fibers.Place,

/// A task is running, maybe in a call that pumps messages.
running: os.atomic.Value(bool) = .init(false),

/// Woken where nothing can run, so the next frame wakes it again.
missed: os.atomic.Value(bool) = .init(false),

/// `t` must not move after this.
pub fn init(t: *WindowThread, fibers: *Fibers, hooked: *const ?*lib.Input) void {
    t.* = .{ .hooked = hooked, .place = .init(fibers) };
    t.place.waker = .{ .ctx = t, .wake = wake };
}

fn wake(ctx: *anyopaque) void {
    const t: *WindowThread = @ptrCast(@alignCast(ctx));
    const i = t.hooked.* orelse return;
    if (!i.post(.run)) t.missed.store(true, .release);
}

/// The game has a window, so run what was missed.
pub fn attached(t: *WindowThread) void {
    t.missed.store(true, .release);
}

/// Call each frame.
pub fn retry(t: *WindowThread) void {
    if (t.missed.swap(false, .acq_rel)) wake(t);
}

/// On the window's thread, for the message.
pub fn run(t: *WindowThread) void {
    // An outer task could hold what this one wants, and C# can't run on its stack
    if (t.place.fibers.inTask() or t.running.swap(true, .acquire)) return t.missed.store(true, .release);
    defer t.running.store(false, .release);
    _ = t.place.poll();
}

pub fn there(t: *const WindowThread) bool {
    return t.owner() != 0;
}

pub fn isHere(t: *const WindowThread) bool {
    const id = t.owner();
    return id != 0 and id == os.thread.currentId();
}

/// The window's thread id, or 0.
fn owner(t: *const WindowThread) u32 {
    const i = t.hooked.* orelse return 0;
    return window.threadOf(i.gameWindow() orelse return 0);
}
