//! Lets tasks run on the game window's thread. Woken by a message, so the game has to be handling them.

const os = @import("lib_os");
const window = @import("lib_window");
const lib = @import("host_input");
const Fibers = @import("host_fibers").Fibers;

const WindowThread = @This();

/// Null until the game's window is found.
hooked: *const ?*lib.Input,

place: Fibers.Place,

/// A task's running, maybe in a call that takes messages itself.
running: os.atomic.Value(bool) = .init(false),

/// It was woken where nothing can run, so the next frame wakes it again.
missed: os.atomic.Value(bool) = .init(false),

/// Where it stays.
pub fn init(t: *WindowThread, fibers: *Fibers, hooked: *const ?*lib.Input) void {
    t.* = .{ .hooked = hooked, .place = .init(fibers) };
    t.place.waker = .{ .ctx = t, .wake = wake };
}

fn wake(ctx: *anyopaque) void {
    const t: *WindowThread = @ptrCast(@alignCast(ctx));
    const i = t.hooked.* orelse return;
    if (!i.post(.run)) t.missed.store(true, .release);
}

/// The game has a window, so run what the last one never got to.
pub fn attached(t: *WindowThread) void {
    t.missed.store(true, .release);
}

/// Wakes up missed work again. Call each frame.
pub fn retry(t: *WindowThread) void {
    if (t.missed.swap(false, .acq_rel)) wake(t);
}

/// On the window's thread, as it takes the message.
pub fn run(t: *WindowThread) void {
    // Nested in a task, it could hold what this one wants, and C# can't run on its stack
    if (t.place.fibers.inTask() or t.running.swap(true, .acquire)) return t.missed.store(true, .release);
    defer t.running.store(false, .release);
    _ = t.place.poll();
}

/// Whether there's a window to wait for.
pub fn there(t: *const WindowThread) bool {
    return t.owner() != 0;
}

pub fn isHere(t: *const WindowThread) bool {
    const id = t.owner();
    return id != 0 and id == os.thread.currentId();
}

/// The thread's id, 0 without a window.
fn owner(t: *const WindowThread) u32 {
    const i = t.hooked.* orelse return 0;
    return window.threadOf(i.gameWindow() orelse return 0);
}
