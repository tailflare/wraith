//! Lets our text boxes use the IME in games that turn it off. The game's `ImmAssociateContext` calls wait.

const Ime = @This();

const std = @import("std");
const os = @import("lib_os");
const hook = @import("host_hook");
const window = @import("lib_window");
const input = @import("root.zig");
const Input = @import("Input.zig");

const sys = os.sys;
const F = sys.Win32.Foundation;
const I = sys.Win32.UI.Input.Ime;
const Atomic = os.atomic.Value;
const Method = hook.Method;
const Handle = window.Handle;
const log = std.log.scoped(.input);

pub const dll = "imm32.dll";

const Associate = Method(onAssociate);
const AssociateEx = Method(onAssociateEx);

/// What the game asked for while it was held.
const Request = union(enum) {
    context: I.HIMC,
    ex: struct { himc: I.HIMC, flags: u32 },
};

allocator: std.mem.Allocator,
in: *Input,

/// Written on any thread, applied on the window thread.
lock: os.sync.Mutex = .{},

typing: bool = false,
placement: ?window.Caret = null,
queued: Atomic(bool) = .init(false),

/// We turned the IME on. Read on any thread.
holding: Atomic(bool) = .init(false),

/// Under `lock`.
game_request: ?Request = null,

pub fn create(allocator: std.mem.Allocator, to: *Input) !*Ime {
    const self = try allocator.create(Ime);
    self.* = .{ .allocator = allocator, .in = to };
    return self;
}

/// Call once imm32 is loaded.
pub fn hookAt(self: *Ime, base: usize) void {
    self.add(Associate, base, "ImmAssociateContext");
    self.add(AssociateEx, base, "ImmAssociateContextEx");
}

fn add(self: *Ime, comptime Of: type, base: usize, comptime name: []const u8) void {
    const at = os.module.findExport(base, name) orelse return;
    _ = Of.add(self, at, input.hooking) catch |err| log.warn("can't keep the IME on for our text: {t}", .{err});
}

/// Call after `leave`. False if a call is stuck, and nothing is freed.
pub fn destroy(self: *Ime) bool {
    const associate = Associate.remove();
    if (!AssociateEx.remove() or !associate) return false;
    self.allocator.destroy(self);
    return true;
}

/// Gives the IME back. Window thread.
pub fn leave(self: *Ime, hwnd: Handle) void {
    if (self.holding.load(.acquire)) self.letGo(hwnd);
}

/// On while one of our text boxes takes text. Any thread.
pub fn setTyping(self: *Ime, on: bool) void {
    {
        self.lock.lock();
        defer self.lock.unlock();
        if (self.typing == on) return;
        self.typing = on;
    }
    self.queue();
}

/// The caret in the game's window. Any thread.
pub fn place(self: *Ime, placement: window.Caret) void {
    {
        self.lock.lock();
        defer self.lock.unlock();
        if (self.placement) |p| if (std.meta.eql(p, placement)) return;
        self.placement = placement;
    }
    self.queue();
}

fn queue(self: *Ime) void {
    if (self.queued.swap(true, .acq_rel)) return;
    if (!self.in.post(.ime)) self.queued.store(false, .release);
}

/// Window thread.
pub fn apply(self: *Ime, hwnd: Handle) void {
    self.queued.store(false, .release);
    const typing, const placement = blk: {
        self.lock.lock();
        defer self.lock.unlock();
        const p = self.placement;
        self.placement = null;
        break :blk .{ self.typing, p };
    };
    if (typing and !self.holding.load(.acquire)) {
        if (sys.opt(I.ImmGetContext(hwnd))) |himc| {
            _ = I.ImmReleaseContext(hwnd, himc);
        } else {
            associateEx(hwnd, sys.none(I.HIMC), I.IACE_DEFAULT);
            self.lock.lock();
            self.game_request = null;
            self.lock.unlock();
            self.holding.store(true, .release);
        }
    } else if (!typing and self.holding.load(.acquire)) {
        self.letGo(hwnd);
    }
    if (typing) if (placement) |p| window.placeIme(hwnd, p);
}

/// Restores what the game last asked for, or off.
fn letGo(self: *Ime, hwnd: Handle) void {
    self.holding.store(false, .release);
    const request = blk: {
        self.lock.lock();
        defer self.lock.unlock();
        defer self.game_request = null;
        break :blk self.game_request orelse Request{ .context = sys.none(I.HIMC) };
    };
    switch (request) {
        .context => |himc| {
            input.bypass.begin();
            defer input.bypass.end();
            _ = I.ImmAssociateContext(hwnd, himc);
        },
        .ex => |r| associateEx(hwnd, r.himc, r.flags),
    }
}

fn associateEx(hwnd: Handle, himc: I.HIMC, flags: u32) void {
    input.bypass.begin();
    defer input.bypass.end();
    _ = I.ImmAssociateContextEx(hwnd, himc, flags);
}

fn isHeld(self: *const Ime, hwnd: Handle) bool {
    return self.holding.load(.acquire) and !input.bypass.active() and self.in.gameWindow() == hwnd;
}

/// The game sees the last context it asked for.
fn onAssociate(self: *Ime, original: I.ImmAssociateContext_fn, hwnd: Handle, himc: I.HIMC) I.HIMC {
    if (!self.isHeld(hwnd)) return original(hwnd, himc);
    self.lock.lock();
    defer self.lock.unlock();
    const was = if (self.game_request) |r| switch (r) {
        .context => |c| c,
        .ex => |e| e.himc,
    } else sys.none(I.HIMC);
    self.game_request = .{ .context = himc };
    return was;
}

fn onAssociateEx(self: *Ime, original: I.ImmAssociateContextEx_fn, hwnd: Handle, himc: I.HIMC, flags: u32) F.BOOL {
    if (!self.isHeld(hwnd)) return original(hwnd, himc, flags);
    self.lock.lock();
    defer self.lock.unlock();
    self.game_request = .{ .ex = .{ .himc = himc, .flags = flags } };
    return sys.of(true);
}
