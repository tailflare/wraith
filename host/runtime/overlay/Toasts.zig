//! `Wraith.Toasts`: short notes over the game. Each times out, or goes with its plugin if it stays.

const std = @import("std");
const os = @import("lib_os");
const kit = @import("lib_ui");
const wraith = @import("wraith");
const Things = @import("../Things.zig");
const Ui = @import("wraith_ui").Wraith.Ui;

const Toasts = @This();

a: std.mem.Allocator,

/// Toasts pushed before the first frame wait here.
drawn: kit.Toasts,

/// For the fields below.
lock: os.sync.Mutex = .{},

staying: std.ArrayList(Staying) = .empty,
last: u32 = 0,

const Staying = struct { id: u32, things: *Things };

pub fn init(a: std.mem.Allocator) Toasts {
    return .{ .a = a, .drawn = .init(a) };
}

/// Call once no plugins are left.
pub fn deinit(t: *Toasts) void {
    t.drawn.deinit();
    t.staying.deinit(t.a);
}

fn push(t: *Toasts, things: *Things, toast: Ui.Toast) u32 {
    t.lock.lock();
    defer t.lock.unlock();
    if (things.isClosing()) return 0;
    t.last +%= 1;
    if (t.last == 0) t.last = 1;
    const id = t.last;
    t.stay(things, id, toast) catch return 0;
    t.drawn.push(id, toast);
    return id;
}

fn update(t: *Toasts, things: *Things, id: u32, toast: Ui.Toast) bool {
    t.lock.lock();
    defer t.lock.unlock();
    if (things.isClosing()) return false;
    if (!t.drawn.update(id, toast)) {
        t.forget(id);
        return false;
    }
    t.stay(things, id, toast) catch return false;
    return true;
}

fn dismiss(t: *Toasts, id: u32) void {
    t.lock.lock();
    defer t.lock.unlock();
    t.forget(id);
    t.drawn.dismiss(id);
}

/// Tracks a toast that stays, to go with its plugin.
fn stay(t: *Toasts, things: *Things, id: u32, toast: Ui.Toast) error{OutOfMemory}!void {
    t.forget(id);
    if (toast.seconds <= 0) try t.staying.append(t.a, .{ .id = id, .things = things });
}

fn forget(t: *Toasts, id: u32) void {
    for (t.staying.items, 0..) |x, i| if (x.id == id) {
        _ = t.staying.swapRemove(i);
        return;
    }
}

/// Call when `things`' plugin unloads. Only its toasts that stay go now.
pub fn leave(t: *Toasts, things: *Things) void {
    t.lock.lock();
    defer t.lock.unlock();
    var i = t.staying.items.len;
    while (i > 0) {
        i -= 1;
        if (t.staying.items[i].things != things) continue;
        t.drawn.dismiss(t.staying.swapRemove(i).id);
    }
}

/// A plugin's `Things`, for its `Wraith.Toasts`.
pub const Api = opaque {
    fn things(x: *Api) *Things {
        return @ptrCast(@alignCast(x));
    }

    fn of(x: *Api) *Toasts {
        return &x.things().display.overlay.toasts;
    }

    pub fn push(x: *Api, toast: Ui.Toast) u32 {
        return x.of().push(x.things(), toast);
    }

    pub fn update(x: *Api, id: u32, toast: Ui.Toast) bool {
        return x.of().update(x.things(), id, toast);
    }

    pub fn dismiss(x: *Api, id: u32) void {
        x.of().dismiss(id);
    }
};
